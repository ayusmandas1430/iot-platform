// Heuristic parser for uploaded Arduino (.ino/.cpp/.h) and Raspberry Pi (.py)
// source files. This is deliberately NOT a compiler/AST parser — it pattern
// matches common idioms (library includes, pinMode/digitalWrite calls,
// GPIO.setup, gpiozero constructors, etc.) to guess: which board the code
// targets, which pins it touches, and which sensor/actuator is on each pin.
// Best-effort by design: unusual code may be missed or mis-tagged, which is
// why every result carries a confidence score and warnings list.

import 'mcu_data.dart';

class DetectedAssignment {
  final String pinName;
  final String componentName;
  final String tag;
  final bool isNew;
  final bool inferredPower;
  const DetectedAssignment({
    required this.pinName,
    required this.componentName,
    required this.tag,
    this.isNew = false,
    this.inferredPower = false,
  });
}

class ParsedSketch {
  final String family;
  final String model;
  final double confidence;
  final List<DetectedAssignment> assignments;
  final List<String> warnings;
  const ParsedSketch({
    required this.family,
    required this.model,
    required this.confidence,
    required this.assignments,
    required this.warnings,
  });
}

// ── Shared keyword → catalogue-name dictionary ───────────────────────────────
// Order matters: first matching keyword wins, so more specific keywords
// (MQ135) are listed before more general ones (MQ / GAS).
final List<MapEntry<RegExp, String>> _keywordCatalogue = [
  MapEntry(RegExp(r'DHT ?22', caseSensitive: false), 'DHT22 Precision Temp & Humid'),
  MapEntry(RegExp(r'DHT ?11', caseSensitive: false), 'DHT11 Temp & Humidity'),
  MapEntry(RegExp(r'DHT', caseSensitive: false), 'DHT11 Temp & Humidity'),
  MapEntry(RegExp(r'DS18B20|ONEWIRE|DALLAS', caseSensitive: false), 'DS18B20 1-Wire Temp'),
  MapEntry(RegExp(r'BMP280', caseSensitive: false), 'BMP280 Pressure & Temp'),
  MapEntry(RegExp(r'BME280', caseSensitive: false), 'BME280 Env Sensor'),
  MapEntry(RegExp(r'MPU ?6050|IMU|GYRO|ACCEL', caseSensitive: false), 'MPU-6050 IMU 6-axis'),
  MapEntry(RegExp(r'TRIG|ECHO|SONIC|ULTRASONIC|HCSR04|HC_SR04', caseSensitive: false), 'HC-SR04 Ultrasonic'),
  MapEntry(RegExp(r'PIR|MOTION', caseSensitive: false), 'PIR Motion Sensor'),
  MapEntry(RegExp(r'MQ ?135', caseSensitive: false), 'MQ-135 Air Quality'),
  MapEntry(RegExp(r'MQ ?7', caseSensitive: false), 'MQ-7 CO Gas'),
  MapEntry(RegExp(r'MQ ?2|GAS|SMOKE', caseSensitive: false), 'MQ-2 Gas / Smoke'),
  MapEntry(RegExp(r'LDR|PHOTO ?RESIST|LIGHT ?SENSOR', caseSensitive: false), 'LDR Photo Resistor'),
  MapEntry(RegExp(r'BH1750', caseSensitive: false), 'BH1750 Light Intensity'),
  MapEntry(RegExp(r'SOIL|MOISTURE', caseSensitive: false), 'Soil Moisture Sensor'),
  MapEntry(RegExp(r'RAIN', caseSensitive: false), 'Rain Drop Sensor'),
  MapEntry(RegExp(r'TURBID', caseSensitive: false), 'Turbidity Sensor'),
  MapEntry(RegExp(r'\bGPS\b|NEO ?6M|NEO ?8M', caseSensitive: false), 'GPS Neo-6M / Neo-8M'),
  MapEntry(RegExp(r'HALL', caseSensitive: false), 'Hall Effect Sensor'),
  MapEntry(RegExp(r'OBSTACLE|IR ?SENSOR', caseSensitive: false), 'IR Obstacle Sensor'),
  MapEntry(RegExp(r'SOUND|\bMIC\b|KY ?037', caseSensitive: false), 'Sound Sensor KY-037'),
  MapEntry(RegExp(r'FLAME|FIRE', caseSensitive: false), 'Flame / Fire Sensor'),
  MapEntry(RegExp(r'MAX30100|PULSE|OXIMETER|HEART', caseSensitive: false), 'MAX30100 Pulse Oximeter'),
  MapEntry(RegExp(r'HX711|LOAD ?CELL', caseSensitive: false), 'Load Cell + HX711'),
  MapEntry(RegExp(r'SERVO'), 'Servo Motor SG90'),
  MapEntry(RegExp(r'STEPPER|A4988', caseSensitive: false), 'Stepper + A4988'),
  MapEntry(RegExp(r'DCMOTOR|DC_MOTOR|L298N', caseSensitive: false), 'DC Motor + L298N'),
  MapEntry(RegExp(r'RELAY', caseSensitive: false), 'Relay 5V (Single)'),
  MapEntry(RegExp(r'BUZZER', caseSensitive: false), 'Buzzer Active'),
  MapEntry(RegExp(r'NEOPIXEL|WS2812|FASTLED', caseSensitive: false), 'WS2812B LED Strip'),
  MapEntry(RegExp(r'\bRGB\b', caseSensitive: false), 'RGB LED Module'),
  MapEntry(RegExp(r'LCD', caseSensitive: false), 'LCD 16×2 I2C'),
  MapEntry(RegExp(r'OLED|SSD1306', caseSensitive: false), 'OLED 0.96" SSD1306'),
  MapEntry(RegExp(r'TFT|ILI9341', caseSensitive: false), 'TFT 2.4" ILI9341'),
  MapEntry(RegExp(r'SIM800|GSM', caseSensitive: false), 'SIM800L GSM Module'),
  MapEntry(RegExp(r'LORA', caseSensitive: false), 'LoRa SX1278'),
  MapEntry(RegExp(r'NRF24|RF24', caseSensitive: false), 'NRF24L01 RF 2.4GHz'),
  MapEntry(RegExp(r'SDCARD|SD_CARD|\bSD\b', caseSensitive: false), 'SD Card Module'),
];

const _actuatorKeywords = [
  'motor', 'pump', 'valve', 'fan', 'relay', 'servo', 'lamp', 'buzzer', 'led',
];

String? _matchKeywordCatalogue(String symbol) {
  for (final entry in _keywordCatalogue) {
    if (entry.key.hasMatch(symbol)) return entry.value;
  }
  return null;
}

String _humanize(String symbol) {
  var s = symbol
      .replaceAll(RegExp(r'_?pin\b', caseSensitive: false), '')
      .replaceAll(RegExp(r'_?PIN\b'), '')
      .trim();
  if (s.isEmpty) s = symbol;
  // snake_case / camelCase -> Title Case
  s = s.replaceAllMapped(RegExp(r'([a-z0-9])([A-Z])'), (m) => '${m[1]} ${m[2]}');
  s = s.replaceAll('_', ' ').trim();
  final words = s.split(RegExp(r'\s+')).where((w) => w.isNotEmpty);
  return words
      .map((w) => w.length <= 3 && w.toUpperCase() == w
          ? w // keep short acronyms as-is (e.g. "IR", "CO2")
          : '${w[0].toUpperCase()}${w.substring(1).toLowerCase()}')
      .join(' ');
}

String _tagFor(String symbol, {required bool isOutput}) {
  final lower = symbol.toLowerCase();
  final looksActuator = _actuatorKeywords.any((k) => lower.contains(k));
  if (looksActuator) return 'Actuator';
  return isOutput ? 'Output' : 'Sensor';
}

// Flattened "family::model" board name list, used for explicit-hint matching.
List<MapEntry<String, String>> _allBoards() {
  final out = <MapEntry<String, String>>[];
  for (final f in mcuFamilies) {
    for (final b in f.boards) {
      out.add(MapEntry(f.name, b));
    }
  }
  return out;
}

MapEntry<String, String>? _findBoardHint(String text, String? fileNameHint) {
  final haystack = ('$text\n${fileNameHint ?? ''}').toLowerCase();
  MapEntry<String, String>? best;
  for (final board in _allBoards()) {
    final needle = board.value.toLowerCase();
    if (needle.length < 3) continue; // avoid noisy tiny matches like "Due"->false hits is fine, keep length filter for very short names
    if (haystack.contains(needle)) {
      if (best == null || needle.length > best.value.length) best = board;
    }
  }
  return best;
}

/// Returns the I2C pin names (typically [SDA, SCL]) for a resolved board key.
List<String> i2cPinsFor(String resolvedKey) {
  final rows = pinLayouts[resolvedKey];
  if (rows == null) return const [];
  return rows.where((r) => r.type == 'I2C').map((r) => r.pin).toList();
}

const Map<String, String> _i2cLibraryKeywords = {
  'Adafruit_BME280': 'BME280 Env Sensor',
  'Adafruit_BMP280': 'BMP280 Pressure & Temp',
  'Adafruit_MPU6050': 'MPU-6050 IMU 6-axis',
  'LiquidCrystal_I2C': 'LCD 16×2 I2C',
  'Adafruit_SSD1306': 'OLED 0.96" SSD1306',
};

/// Returns the resolved I2C pin -> component-name assignment for every
/// known I2C-only library referenced in [source] (no discrete pin to parse
/// out — the sensor just rides the board's SDA/SCL pair).
Map<String, String> matchI2cLibraries(String source, String resolvedKey) {
  final out = <String, String>{};
  for (final entry in _i2cLibraryKeywords.entries) {
    if (!RegExp(entry.key, caseSensitive: false).hasMatch(source)) continue;
    for (final pin in i2cPinsFor(resolvedKey)) {
      out[pin] = entry.value;
    }
  }
  return out;
}

/// Returns the (GND pin name, power pin name) for a resolved board key,
/// or nulls if the board has no such row in its layout.
MapEntry<String?, String?> powerPinsFor(String resolvedKey) {
  final rows = pinLayouts[resolvedKey];
  if (rows == null) return const MapEntry(null, null);
  String? gnd;
  String? power;
  for (final row in rows) {
    if (row.type == 'GND' && gnd == null) gnd = row.pin;
    if (row.type == 'Power' && power == null) {
      final n = row.pin.toUpperCase();
      if (n == '5V' || n == '3V3' || n == 'VCC') power = row.pin;
    }
  }
  return MapEntry(gnd, power);
}

// ── .ino / .cpp / .h parsing ─────────────────────────────────────────────────

ParsedSketch parseInoSource(String source, {String? fileNameHint}) {
  final warnings = <String>[];

  // ── 1. Board detection ──────────────────────────────────────────────────
  String family = 'Arduino';
  String model = 'Uno R3';
  double confidence = 0.35;

  final hint = _findBoardHint(source, fileNameHint);
  if (hint != null) {
    family = hint.key;
    model = hint.value;
    confidence = 0.9;
  } else if (RegExp(r'#include\s*[<"]WiFi\.h[>"]').hasMatch(source) ||
      RegExp(r'\bledc(Attach|Setup)\b|esp_[a-z_]+\(|Wire\.begin\(\s*21\s*,\s*22\s*\)')
          .hasMatch(source)) {
    family = 'ESP32';
    model = 'WROOM-32';
    confidence = 0.7;
  } else if (RegExp(r'#include\s*[<"]ArduinoBLE\.h[>"]').hasMatch(source)) {
    family = 'Arduino';
    model = 'Nano 33 BLE';
    confidence = 0.65;
  } else if (RegExp(r'#include\s*[<"]WiFiNINA\.h[>"]').hasMatch(source)) {
    family = 'Arduino';
    model = 'Nano 33 IoT';
    confidence = 0.65;
  } else if (RegExp(r'\bP[ABC]\d{1,2}\b').hasMatch(source) ||
      RegExp(r'HAL_[A-Za-z_]+\(|#include\s*[<"]stm32', caseSensitive: false)
          .hasMatch(source)) {
    family = 'STM32';
    model = 'Blue Pill (F103C8)';
    confidence = 0.55;
  } else {
    final pinNums = RegExp(r'\b(?:pinMode|digitalWrite|digitalRead)\s*\(\s*(\d{1,2})')
        .allMatches(source)
        .map((m) => int.tryParse(m.group(1)!) ?? 0);
    final maxPin = pinNums.isEmpty ? 0 : pinNums.reduce((a, b) => a > b ? a : b);
    if (maxPin >= 22 && maxPin <= 53) {
      family = 'Arduino';
      model = 'Mega 2560';
      confidence = 0.55;
    }
  }

  final resolvedKey = resolveKey(model);

  // ── 2. Symbol table: NAME -> pin token ("13" or "A0") ───────────────────
  final symbols = <String, String>{};
  bool looksPinLike(String name, String value) =>
      RegExp(r'pin', caseSensitive: false).hasMatch(name) ||
      name.toUpperCase() == name ||
      RegExp(r'^A?\d{1,2}$').hasMatch(value);

  for (final m in RegExp(r'#define\s+(\w+)\s+(A?\d{1,2})\b').allMatches(source)) {
    final name = m.group(1)!;
    final value = m.group(2)!;
    if (looksPinLike(name, value)) symbols[name] = value;
  }
  for (final m in RegExp(
          r'(?:const\s+)?(?:int|uint8_t|byte)\s+(\w+)\s*=\s*(A?\d{1,2})\s*;')
      .allMatches(source)) {
    final name = m.group(1)!;
    final value = m.group(2)!;
    if (looksPinLike(name, value)) symbols[name] = value;
  }

  String? resolvePinToken(String token) {
    if (RegExp(r'^A?\d{1,2}$').hasMatch(token)) return token;
    return symbols[token];
  }

  String formatPin(String token) {
    // token is a bare number ("13") or already analog ("A0").
    if (token.startsWith('A')) return token;
    final n = int.tryParse(token);
    if (n == null) return token;
    if (resolvedKey.startsWith('GPIO') || resolvedKey.contains('WROOM') ||
        resolvedKey.contains('WROVER') || resolvedKey.startsWith('ESP32') ||
        resolvedKey == 'TTGO T-Display') {
      return 'GPIO $n';
    }
    if (resolvedKey.startsWith('Pico')) return 'GP$n';
    if (resolvedKey.contains('Pill') || resolvedKey.contains('Nucleo')) {
      return 'P$token'; // rarely hit; STM32 detection above prefers PA/PB tokens directly
    }
    return 'D$n';
  }

  final found = <String, MapEntry<String, bool>>{}; // pin -> (component, isOutput)
  final newComponents = <String>{};

  void register(String pinToken, String componentName,
      {required bool isOutput}) {
    final resolved = resolvePinToken(pinToken);
    if (resolved == null) {
      warnings.add('Could not resolve a numeric pin for "$pinToken"');
      return;
    }
    final pinName = formatPin(resolved);
    found[pinName] = MapEntry(componentName, isOutput);
  }

  // Known library constructor signatures.
  for (final m in RegExp(r'DHT\s*\w+\s*\(\s*(\w+)\s*,\s*(DHT11|DHT22|DHT21)\s*\)')
      .allMatches(source)) {
    final pinTok = m.group(1)!;
    final kind = m.group(2)!;
    register(pinTok,
        kind == 'DHT22' ? 'DHT22 Precision Temp & Humid' : 'DHT11 Temp & Humidity',
        isOutput: false);
  }
  for (final m in RegExp(r'(\w+)\s*\.\s*attach\s*\(\s*(\w+)\s*\)').allMatches(source)) {
    register(m.group(2)!, 'Servo Motor SG90', isOutput: true);
  }
  final trig = RegExp(r'(?:TRIG\w*)\s*=\s*(\d{1,2})', caseSensitive: false).firstMatch(source);
  final echo = RegExp(r'(?:ECHO\w*)\s*=\s*(\d{1,2})', caseSensitive: false).firstMatch(source);
  if (trig != null) register(trig.group(1)!, 'HC-SR04 Ultrasonic', isOutput: true);
  if (echo != null) register(echo.group(1)!, 'HC-SR04 Ultrasonic', isOutput: false);
  for (final m in RegExp(r'OneWire\s+\w+\s*\(\s*(\w+)\s*\)').allMatches(source)) {
    register(m.group(1)!, 'DS18B20 1-Wire Temp', isOutput: false);
  }

  // pinMode-driven generic pins (symbol-name based).
  for (final m in RegExp(r'pinMode\s*\(\s*(\w+)\s*,\s*(OUTPUT|INPUT|INPUT_PULLUP)\s*\)')
      .allMatches(source)) {
    final tok = m.group(1)!;
    final direction = m.group(2)!;
    final isOutput = direction == 'OUTPUT';
    final resolved = resolvePinToken(tok);
    if (resolved == null) continue;
    final pinName = formatPin(resolved);
    if (found.containsKey(pinName)) continue; // already matched by a library signature
    final keyword = _matchKeywordCatalogue(tok);
    if (keyword != null) {
      found[pinName] = MapEntry(keyword, isOutput);
    } else {
      final name = _humanize(tok);
      newComponents.add(name);
      found[pinName] = MapEntry(name, isOutput);
    }
  }

  // analogRead-driven analog pins not already covered.
  for (final m in RegExp(r'analogRead\s*\(\s*(\w+)\s*\)').allMatches(source)) {
    final tok = m.group(1)!;
    final resolved = resolvePinToken(tok) ?? (RegExp(r'^A\d$').hasMatch(tok) ? tok : null);
    if (resolved == null) continue;
    final pinName = formatPin(resolved);
    if (found.containsKey(pinName)) continue;
    final keyword = _matchKeywordCatalogue(tok) ?? 'LDR Photo Resistor';
    found[pinName] = MapEntry(keyword, false);
  }

  // I2C-only libraries (no discrete data pin — ride the board's SDA/SCL pair).
  for (final entry in matchI2cLibraries(source, resolvedKey).entries) {
    found[entry.key] = MapEntry(entry.value, false);
  }

  // ── 3. Build assignments + implicit GND/VCC tagging ─────────────────────
  final assignments = <DetectedAssignment>[];
  final distinctComponents = <String, bool>{}; // name -> isOutput(any)
  for (final entry in found.entries) {
    final name = entry.value.key;
    final isOutput = entry.value.value;
    final isNew = newComponents.contains(name);
    final tag = isNew
        ? _tagFor(name, isOutput: isOutput)
        : (componentCatalogue.firstWhere(
                (c) => c['name'] == name,
                orElse: () => {'tag': isOutput ? 'Actuator' : 'Sensor'})['tag']
            as String);
    assignments.add(DetectedAssignment(
      pinName: entry.key,
      componentName: name,
      tag: tag,
      isNew: isNew,
    ));
    distinctComponents[name] = isOutput;
  }

  if (distinctComponents.isNotEmpty) {
    final power = powerPinsFor(resolvedKey);
    for (final name in distinctComponents.keys) {
      if (power.key != null) {
        assignments.add(DetectedAssignment(
          pinName: power.key!,
          componentName: name,
          tag: 'Sensor',
          inferredPower: true,
        ));
      }
      if (power.value != null) {
        assignments.add(DetectedAssignment(
          pinName: power.value!,
          componentName: name,
          tag: 'Sensor',
          inferredPower: true,
        ));
      }
    }
  }

  if (assignments.isEmpty) {
    warnings.add('No recognizable pin usage found in this file.');
  }

  return ParsedSketch(
    family: family,
    model: model,
    confidence: confidence,
    assignments: assignments,
    warnings: warnings,
  );
}

// ── .py (Raspberry Pi) parsing ───────────────────────────────────────────────

const Map<String, String> _gpiozeroMap = {
  'Buzzer': 'Buzzer Active',
  'Motor': 'DC Motor + L298N',
  'Servo': 'Servo Motor SG90',
  'MotionSensor': 'PIR Motion Sensor',
  'LightSensor': 'LDR Photo Resistor',
  'DistanceSensor': 'HC-SR04 Ultrasonic',
};

ParsedSketch parsePySource(String source, {String? fileNameHint}) {
  final warnings = <String>[];

  // ── 1. Board detection ──────────────────────────────────────────────────
  String family = 'Raspberry Pi';
  String model = 'Pi 4 Model B';
  double confidence = 0.4;

  final hint = _findBoardHint(source, fileNameHint);
  if (hint != null) {
    family = hint.key;
    model = hint.value;
    confidence = 0.9;
  } else if (RegExp(r'from\s+machine\s+import\s+Pin|import\s+machine').hasMatch(source)) {
    model = RegExp(r'\bnetwork\b|WLAN\(').hasMatch(source) ? 'Pico W' : 'Pico';
    confidence = 0.6;
  } else if (RegExp(r'board\.GP\d+').hasMatch(source)) {
    model = 'Pico';
    confidence = 0.55;
  } else if (RegExp(r'import\s+RPi\.GPIO|from\s+RPi\s+import\s+GPIO|from\s+gpiozero\s+import|board\.D\d+')
      .hasMatch(source)) {
    model = 'Pi 4 Model B';
    confidence = 0.55;
  } else {
    warnings.add('Could not find a strong Raspberry Pi signal (RPi.GPIO / gpiozero / board); defaulting to Pi 4 Model B.');
  }

  final resolvedKey = resolveKey(model);
  final isPico = resolvedKey.startsWith('Pico');

  String formatPin(int n) => isPico ? 'GP$n' : 'GPIO $n';

  // ── 2. Symbol table: NAME -> pin number, from plain `name = 17` assigns ──
  final symbols = <String, int>{};
  for (final m in RegExp(r'^\s*(\w+)\s*=\s*(\d{1,2})\s*$', multiLine: true)
      .allMatches(source)) {
    final name = m.group(1)!;
    final value = int.parse(m.group(2)!);
    if (RegExp(r'pin', caseSensitive: false).hasMatch(name) ||
        name.toUpperCase() == name) {
      symbols[name] = value;
    }
  }

  int? resolveToken(String token) {
    final n = int.tryParse(token);
    if (n != null) return n;
    return symbols[token];
  }

  final found = <String, MapEntry<String, bool>>{};
  final newComponents = <String>{};

  void register(int pin, String componentName, {required bool isOutput}) {
    found[formatPin(pin)] = MapEntry(componentName, isOutput);
  }

  // gpiozero: ClassName(pin) or ClassName(echo=x, trigger=y)
  for (final entry in _gpiozeroMap.entries) {
    if (entry.key == 'DistanceSensor') {
      for (final m in RegExp(entry.key + r'\s*\(\s*echo\s*=\s*(\d{1,2})\s*,\s*trigger\s*=\s*(\d{1,2})')
          .allMatches(source)) {
        register(int.parse(m.group(1)!), entry.value, isOutput: false);
        register(int.parse(m.group(2)!), entry.value, isOutput: true);
      }
      continue;
    }
    for (final m in RegExp(entry.key + r'\s*\(\s*(\d{1,2})\s*\)').allMatches(source)) {
      register(int.parse(m.group(1)!), entry.value, isOutput: entry.key != 'MotionSensor' && entry.key != 'LightSensor');
    }
  }
  for (final m in RegExp(r'\bButton\s*\(\s*(\d{1,2})\s*\)').allMatches(source)) {
    final pin = int.parse(m.group(1)!);
    const name = 'Button';
    newComponents.add(name);
    found[formatPin(pin)] = const MapEntry(name, false);
  }

  // CircuitPython/Blinka: adafruit_xxx(... board.Dn / board.GPn ...)
  for (final m in RegExp(r'adafruit_dht\.(DHT11|DHT22)\s*\(\s*board\.(?:D|GP)(\d{1,2})',
          caseSensitive: false)
      .allMatches(source)) {
    final kind = m.group(1)!.toUpperCase();
    register(int.parse(m.group(2)!),
        kind == 'DHT22' ? 'DHT22 Precision Temp & Humid' : 'DHT11 Temp & Humidity',
        isOutput: false);
  }
  // I2C-only libraries (no discrete data pin — ride the board's SDA/SCL pair).
  for (final entry in matchI2cLibraries(source, resolvedKey).entries) {
    found[entry.key] = MapEntry(entry.value, false);
  }

  // RPi.GPIO: GPIO.setup(pin, GPIO.OUT/IN) + GPIO.output/input(pin, ...)
  for (final m in RegExp(r'GPIO\.setup\s*\(\s*(\w+)\s*,\s*GPIO\.(OUT|IN)\b')
      .allMatches(source)) {
    final tok = m.group(1)!;
    final isOutput = m.group(2)! == 'OUT';
    final pin = resolveToken(tok);
    if (pin == null) {
      warnings.add('Could not resolve a numeric pin for "$tok"');
      continue;
    }
    final pinName = formatPin(pin);
    if (found.containsKey(pinName)) continue;
    final keyword = _matchKeywordCatalogue(tok);
    if (keyword != null) {
      found[pinName] = MapEntry(keyword, isOutput);
    } else {
      final name = _humanize(tok);
      newComponents.add(name);
      found[pinName] = MapEntry(name, isOutput);
    }
  }

  // ── 3. Build assignments + implicit GND/VCC tagging ─────────────────────
  final assignments = <DetectedAssignment>[];
  final distinctComponents = <String, bool>{};
  for (final entry in found.entries) {
    final name = entry.value.key;
    final isOutput = entry.value.value;
    final isNew = newComponents.contains(name);
    final tag = isNew
        ? _tagFor(name, isOutput: isOutput)
        : (componentCatalogue.firstWhere(
                (c) => c['name'] == name,
                orElse: () => {'tag': isOutput ? 'Actuator' : 'Sensor'})['tag']
            as String);
    assignments.add(DetectedAssignment(
      pinName: entry.key,
      componentName: name,
      tag: tag,
      isNew: isNew,
    ));
    distinctComponents[name] = isOutput;
  }

  if (distinctComponents.isNotEmpty) {
    final power = powerPinsFor(resolvedKey);
    for (final name in distinctComponents.keys) {
      if (power.key != null) {
        assignments.add(DetectedAssignment(
          pinName: power.key!,
          componentName: name,
          tag: 'Sensor',
          inferredPower: true,
        ));
      }
      if (power.value != null) {
        assignments.add(DetectedAssignment(
          pinName: power.value!,
          componentName: name,
          tag: 'Sensor',
          inferredPower: true,
        ));
      }
    }
  }

  if (assignments.isEmpty) {
    warnings.add('No recognizable pin usage found in this file.');
  }

  return ParsedSketch(
    family: family,
    model: model,
    confidence: confidence,
    assignments: assignments,
    warnings: warnings,
  );
}
