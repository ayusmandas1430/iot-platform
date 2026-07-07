import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import '../services/github_api.dart';
import '../serial_port_stub.dart'
    if (dart.library.ffi) 'package:libserialport/libserialport.dart';

enum _LogLevel { system, info, success, warn, error, data }

class _LogEntry {
  final DateTime time;
  final String text;
  final _LogLevel level;
  _LogEntry(this.text, this.level) : time = DateTime.now();
}

class CodeEditorPage extends StatefulWidget {
  final String fileName;
  final int? projectId;
  final String? remotePath;
  final bool autoCompile;
  final bool autoExecute;
  final String? board;
  final String? port;
  // View button: read-only code, no serial monitor / execute UI at all.
  final bool viewOnly;

  const CodeEditorPage({
    super.key,
    required this.fileName,
    this.projectId,
    this.remotePath,
    this.autoCompile = false,
    this.autoExecute = false,
    this.board,
    this.port,
    this.viewOnly = false,
  });

  @override
  State<CodeEditorPage> createState() => _CodeEditorPageState();
}

class _CodeEditorPageState extends State<CodeEditorPage> {
  final TextEditingController _codeController = TextEditingController(
    text: """void setup() {
  Serial.begin(115200);
  pinMode(2, OUTPUT);
}

void loop() {
  digitalWrite(2, HIGH);
  Serial.println("LED ON");
  delay(1000);
  digitalWrite(2, LOW);
  Serial.println("LED OFF");
  delay(1000);
}""",
  );

  static const int _maxLogLines = 600;
  final List<_LogEntry> _logs = [
    _LogEntry('Serial Monitor started', _LogLevel.system)
  ];

  bool isCompiling = false;
  int? _flashPercent;
  bool _flashComplete = false;

  bool _loadingRemote = false;
  bool _portOpen = false;
  bool _portConnecting = false;

  // Web has no direct USB/serial access, so live serial reads are proxied
  // through the backend's SSE bridge instead of libserialport.
  http.Client? _flashClient;
  http.Client? _webStreamClient;
  StreamSubscription<Map<String, dynamic>>? _webStreamSub;

  // ---------------- Execute (Start/Stop) sensor streaming ----------------
  String? _esp32Ip;
  bool _sensorRunning = false;
  bool _controlLoading = false;
  bool _pendingAutoExecute = false;
  final RegExp _ipRegex =
      RegExp(r'ESP32 IP:\s*(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})');

  // Accumulates partial serial reads so lines split across chunks still parse correctly
  String _lineBuffer = '';

  // ---------------- Live sensor readings parsed from serial stream ----------------
  int? _liveMq2;
  int? _liveMq3;
  int? _liveMq135;
  double? _liveTemp;
  double? _liveHumidity;
  String? _liveStatus; // NORMAL / ALERT
  int? _lastHttpCode;
  DateTime? _lastReadingAt;

  final RegExp _mq2Regex = RegExp(r'MQ2:\s*(\d+)');
  final RegExp _mq3Regex = RegExp(r'MQ3:\s*(\d+)');
  final RegExp _mq135Regex = RegExp(r'MQ135:\s*(\d+)');
  final RegExp _tempRegex = RegExp(r'Temperature:\s*([\d.]+)');
  final RegExp _humRegex = RegExp(r'Humidity:\s*([\d.]+)');
  final RegExp _statusRegex = RegExp(r'STATUS:\s*(NORMAL|ALERT)');
  final RegExp _httpRegex = RegExp(r'HTTP Response:\s*(-?\d+)');

  SerialPort? _serialPort;
  SerialPortReader? _serialReader;
  StreamSubscription<Uint8List>? _serialSubscription;

  final ScrollController _serialScrollController = ScrollController();

  bool get _serialAvailable => !kIsWeb;

  // Guards every setState() reachable from an async gap (awaits, stream
  // events, .then() callbacks) so a callback firing after the page was
  // navigated away from doesn't crash with "setState() called after dispose()".
  void _safeSetState(VoidCallback fn) {
    if (!mounted) return;
    setState(fn);
  }

  void _log(String text, {_LogLevel level = _LogLevel.data}) {
    _logs.add(_LogEntry(text, level));
    if (_logs.length > _maxLogLines) {
      _logs.removeRange(0, _logs.length - _maxLogLines);
    }
  }

  _LogLevel _levelFromString(String? raw) {
    switch (raw) {
      case 'success':
        return _LogLevel.success;
      case 'warn':
        return _LogLevel.warn;
      case 'error':
        return _LogLevel.error;
      default:
        return _LogLevel.info;
    }
  }

  void _clearLogs() {
    setState(() => _logs.clear());
  }

  Future<void> _copyLogs() async {
    final text = _logs.map((e) => '${_fmtTime(e.time)}  ${e.text}').join('\n');
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Copied ${_logs.length} line(s) to clipboard')),
    );
  }

  String _fmtTime(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}:${t.second.toString().padLeft(2, '0')}';

  Future<void> loadRemoteContent(String projectFilePath, int projectId) async {
    _safeSetState(() => _loadingRemote = true);
    try {
      final content = await GithubApi.fetchFile(projectId, projectFilePath);
      if (!mounted) return;
      _codeController.text = content;
    } catch (_) {
      // ignore
    } finally {
      _safeSetState(() => _loadingRemote = false);
    }
  }

  // Parses the backend's SSE stream (`data: {...}\n\n` events) out of a raw
  // byte stream — shared by /arduino/flash (compile+upload progress) and
  // /arduino/serial/stream (live serial passthrough for the web build).
  Stream<Map<String, dynamic>> _parseSse(Stream<List<int>> byteStream) async* {
    var buffer = '';
    await for (final chunk in byteStream.transform(utf8.decoder)) {
      buffer += chunk;
      var splitAt = buffer.indexOf('\n\n');
      while (splitAt != -1) {
        final rawEvent = buffer.substring(0, splitAt);
        buffer = buffer.substring(splitAt + 2);
        for (final line in rawEvent.split('\n')) {
          if (line.startsWith('data:')) {
            final jsonStr = line.substring(5).trim();
            if (jsonStr.isNotEmpty) {
              try {
                yield jsonDecode(jsonStr) as Map<String, dynamic>;
              } catch (_) {
                // ignore malformed event
              }
            }
          }
        }
        splitAt = buffer.indexOf('\n\n');
      }
    }
  }

  Future<void> _compileAndFlash() async {
    if (!mounted) return;
    setState(() {
      isCompiling = true;
      _flashPercent = 0;
      _flashComplete = false;
      _log('Flash request sent...', level: _LogLevel.system);
    });

    final client = http.Client();
    _flashClient = client;
    try {
      final request = http.Request(
        'POST',
        Uri.parse('${GithubApi.baseUrl}/arduino/flash'),
      );
      request.headers['Content-Type'] = 'application/json';
      request.body = jsonEncode({
        'board': widget.board ?? '',
        'port': widget.port ?? '',
        'code': _codeController.text,
        'fileName': widget.fileName,
        'projectId': widget.projectId,
        'remotePath': widget.remotePath,
      });

      final streamed = await client.send(request);
      if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
        final body = await streamed.stream.bytesToString();
        throw Exception(
            'HTTP ${streamed.statusCode}${body.isNotEmpty ? ': $body' : ''}');
      }

      await for (final event in _parseSse(streamed.stream)) {
        if (!mounted) break;
        switch (event['type']) {
          case 'log':
            setState(() => _log(event['message']?.toString() ?? '',
                level: _levelFromString(event['level']?.toString())));
            break;
          case 'progress':
            setState(() => _flashPercent = (event['percent'] as num?)?.toInt());
            break;
          case 'missing_libraries':
            final libs = (event['libraries'] as List?)?.join(', ') ?? '';
            setState(
                () => _log('Missing libraries: $libs', level: _LogLevel.warn));
            break;
          case 'complete':
            setState(() {
              _flashPercent = 100;
              _flashComplete = true;
              _log(event['message']?.toString() ?? 'Upload complete',
                  level: _LogLevel.success);
            });
            break;
          case 'error':
            setState(() => _log(event['message']?.toString() ?? 'Unknown error',
                level: _LogLevel.error));
            break;
        }
        _scrollToBottom();
      }

      if (!mounted) return;
      if (_flashComplete &&
          !_portOpen &&
          widget.port != null &&
          widget.port!.isNotEmpty) {
        await _connectSerial();
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _log('Flash error: $e', level: _LogLevel.error));
    } finally {
      client.close();
      if (identical(_flashClient, client)) _flashClient = null;
      if (mounted) setState(() => isCompiling = false);
    }
  }

  Future<void> _connectSerial() async {
    if (widget.port == null || widget.port!.isEmpty) {
      _safeSetState(() => _log('No port selected.', level: _LogLevel.warn));
      return;
    }
    if (_serialAvailable) {
      await _connectNativeSerial();
    } else {
      await _connectWebSerialStream();
    }
  }

  // Web build: no libserialport access, so ask the backend to open the port
  // on our behalf and relay lines over SSE (see /api/arduino/serial/stream).
  Future<void> _connectWebSerialStream() async {
    _safeSetState(() {
      _portConnecting = true;
      _log('Connecting to ${widget.port} via backend...',
          level: _LogLevel.system);
    });
    if (!mounted) return;

    _disconnectSerial();
    final client = http.Client();
    _webStreamClient = client;

    try {
      final uri = Uri.parse(
        '${GithubApi.baseUrl}/arduino/serial/stream'
        '?port=${Uri.encodeComponent(widget.port!)}&baud=115200',
      );
      final streamed = await client.send(http.Request('GET', uri));
      if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
        throw Exception('HTTP ${streamed.statusCode}');
      }

      _safeSetState(() {
        _portOpen = true;
        _log('Connected to ${widget.port}.', level: _LogLevel.success);
      });

      _webStreamSub = _parseSse(streamed.stream).listen(
        (event) {
          if (!mounted) return;
          switch (event['type']) {
            case 'log':
              setState(() => _log(event['message']?.toString() ?? '',
                  level: _LogLevel.info));
              break;
            case 'data':
              final line = event['line'] as String? ?? '';
              setState(() => _log(line, level: _LogLevel.data));
              _maybeCaptureEsp32Ip(line);
              _parseLiveReadings(line);
              _postSerialLineToBackend(line);
              break;
            case 'error':
              setState(() => _log(event['message']?.toString() ?? '',
                  level: _LogLevel.error));
              break;
          }
          _scrollToBottom();
        },
        onError: (error) {
          _safeSetState(
              () => _log('Stream error: $error', level: _LogLevel.error));
        },
        onDone: () {
          _safeSetState(() {
            _log('Disconnected.', level: _LogLevel.warn);
            _portOpen = false;
          });
        },
        cancelOnError: true,
      );
    } catch (error) {
      _safeSetState(
          () => _log('Connection failed: $error', level: _LogLevel.error));
      _disconnectSerial();
    } finally {
      _safeSetState(() => _portConnecting = false);
    }
  }

  Future<void> _connectNativeSerial() async {
    _safeSetState(() {
      _portConnecting = true;
      _log('Connecting to ${widget.port}...', level: _LogLevel.system);
    });
    if (!mounted) return;

    try {
      _disconnectSerial();
      await Future.delayed(const Duration(milliseconds: 500));
      if (!mounted) return;
      _serialPort = SerialPort(widget.port!);

      final config = SerialPortConfig()
        ..baudRate = 115200
        ..bits = 8
        ..parity = SerialPortParity.none
        ..stopBits = 1
        ..setFlowControl(SerialPortFlowControl.none);
      _serialPort!.config = config;

      if (!_serialPort!.openRead()) {
        throw Exception('Unable to open port ${widget.port}');
      }

      _safeSetState(() {
        _portOpen = true;
        _log('Connected to ${widget.port}.', level: _LogLevel.success);
      });

      _startSerialReader();
    } catch (error) {
      _safeSetState(
          () => _log('Connection failed: $error', level: _LogLevel.error));
      _disconnectSerial();
    } finally {
      _safeSetState(() => _portConnecting = false);
    }
  }

  void _startSerialReader() {
    _serialReader?.close();
    _serialSubscription?.cancel();

    if (_serialPort == null || !_serialPort!.isOpen) return;

    _serialReader = SerialPortReader(_serialPort!);
    _serialSubscription = _serialReader!.stream.listen(
      (Uint8List bytes) async {
        if (!mounted) return;
        // libserialport gives bytes, we decode as UTF-8 (best-effort)
        final text = utf8.decode(bytes, allowMalformed: true);

        // Buffer into complete lines - a single read can split a line mid-word
        // (e.g. "Temperat" then "ure: 28.50"), which would silently break regex
        // matches and produce broken half-lines in the log view.
        _lineBuffer += text;
        final lines = _lineBuffer.split('\n');
        _lineBuffer = lines
            .removeLast(); // keep any incomplete trailing line for next chunk
        if (lines.isNotEmpty) {
          setState(() {
            for (final line in lines) {
              if (line.trim().isEmpty) continue;
              _log(line, level: _LogLevel.data);
            }
          });
          _scrollToBottom();
        }
        for (final line in lines) {
          _maybeCaptureEsp32Ip(line);
          _parseLiveReadings(line);
        }
        await _postSerialLineToBackend(text);
      },
      onError: (error) {
        _safeSetState(() => _log('Read error: $error', level: _LogLevel.error));
      },
      onDone: () {
        _safeSetState(() {
          _log('Disconnected.', level: _LogLevel.warn);
          _portOpen = false;
        });
      },
      cancelOnError: true,
    );
  }

  void _disconnectSerial() {
    _webStreamSub?.cancel();
    _webStreamSub = null;
    _webStreamClient?.close();
    _webStreamClient = null;

    _serialSubscription?.cancel();
    _serialSubscription = null;

    _serialReader?.close();
    _serialReader = null;

    if (_serialPort?.isOpen == true) {
      _serialPort?.close();
    }

    _serialPort?.dispose();
    _serialPort = null;

    _safeSetState(() {
      _portOpen = false;
    });
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_serialScrollController.hasClients) {
        _serialScrollController
            .jumpTo(_serialScrollController.position.maxScrollExtent);
      }
    });
  }

  // Watches serial output for the "ESP32 IP: x.x.x.x" line the firmware prints on WiFi connect,
  // so the Execute button knows where to send start/stop commands without manual entry.
  void _maybeCaptureEsp32Ip(String chunk) {
    final match = _ipRegex.firstMatch(chunk);
    if (match != null) {
      final ip = match.group(1);
      if (ip != null && ip != _esp32Ip) {
        setState(() {
          _esp32Ip = ip;
          _log('Detected ESP32 IP: $ip — Execute is ready.',
              level: _LogLevel.success);
        });
        if (_pendingAutoExecute && !_sensorRunning) {
          _pendingAutoExecute = false;
          _toggleSensorExecution();
        }
      }
    }
  }

  // Parses incoming serial text for sensor reading lines printed by the firmware
  // (MQ2:, MQ3:, MQ135:, Temperature:, Humidity:, STATUS:) and updates the
  // live readings panel in real time. Any subset found in a chunk is applied;
  // missing fields simply keep their last known value.
  void _parseLiveReadings(String chunk) {
    final mq2 = _mq2Regex.firstMatch(chunk);
    final mq3 = _mq3Regex.firstMatch(chunk);
    final mq135 = _mq135Regex.firstMatch(chunk);
    final temp = _tempRegex.firstMatch(chunk);
    final hum = _humRegex.firstMatch(chunk);
    final status = _statusRegex.firstMatch(chunk);
    final httpCode = _httpRegex.firstMatch(chunk);

    if (mq2 == null &&
        mq3 == null &&
        mq135 == null &&
        temp == null &&
        hum == null &&
        status == null &&
        httpCode == null) {
      return;
    }

    setState(() {
      if (mq2 != null) _liveMq2 = int.tryParse(mq2.group(1)!);
      if (mq3 != null) _liveMq3 = int.tryParse(mq3.group(1)!);
      if (mq135 != null) _liveMq135 = int.tryParse(mq135.group(1)!);
      if (temp != null) _liveTemp = double.tryParse(temp.group(1)!);
      if (hum != null) _liveHumidity = double.tryParse(hum.group(1)!);
      if (status != null) _liveStatus = status.group(1);
      if (httpCode != null) _lastHttpCode = int.tryParse(httpCode.group(1)!);
      _lastReadingAt = DateTime.now();
    });
  }

  // Bridges raw serial output into the backend's readings store so the
  // dashboard's "Live Sensor Readings" panel shows the same live data the
  // Serial Monitor is receiving over USB — used by both the native and web
  // (SSE) serial paths. Never allowed to break serial monitoring on failure.
  Future<void> _postSerialLineToBackend(String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;

    try {
      await http.post(
        Uri.parse('${GithubApi.baseUrl}/realtime/data'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'project_id': widget.projectId,
          'hardware_id': widget.port ?? widget.board ?? 'esp32',
          'sensor_type': 'serial',
          'readings': {
            'serial_line': trimmed,
          },
        }),
      );
    } catch (_) {
      // Backend unreachable or request failed — ignore, keep monitoring.
    }
  }

  // Calls the ESP32's local /start or /stop endpoint directly over the LAN.
  Future<void> _toggleSensorExecution() async {
    if (_esp32Ip == null) {
      setState(() => _log(
          'No ESP32 IP detected yet. Connect and wait for WiFi to come up first.',
          level: _LogLevel.warn));
      return;
    }

    final action = _sensorRunning ? 'stop' : 'start';
    setState(() => _controlLoading = true);

    try {
      final res = await http
          .post(Uri.parse('http://$_esp32Ip/$action'))
          .timeout(const Duration(seconds: 5));

      if (!mounted) return;

      if (res.statusCode >= 200 && res.statusCode < 300) {
        setState(() {
          _sensorRunning = !_sensorRunning;
          _log('Sensor streaming ${_sensorRunning ? "STARTED" : "STOPPED"}.',
              level: _sensorRunning ? _LogLevel.success : _LogLevel.warn);
          if (!_sensorRunning) {
            // Clear stale readings so the panel doesn't imply live data while stopped.
            _liveMq2 = null;
            _liveMq3 = null;
            _liveMq135 = null;
            _liveTemp = null;
            _liveHumidity = null;
            _liveStatus = null;
            _lastReadingAt = null;
          }
        });
      } else {
        setState(() => _log('Execute failed: HTTP ${res.statusCode}',
            level: _LogLevel.error));
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _log('Execute error: $e', level: _LogLevel.error));
    } finally {
      if (mounted) setState(() => _controlLoading = false);
    }
  }

  @override
  void initState() {
    super.initState();

    if (widget.viewOnly) {
      // View is a pure read-only code viewer — nothing to load beyond the source.
      if (widget.projectId != null && widget.remotePath != null) {
        loadRemoteContent(widget.remotePath!, widget.projectId!);
      }
      return;
    }

    if (widget.autoExecute) {
      _pendingAutoExecute = true;
    }

    if (widget.projectId != null && widget.remotePath != null) {
      loadRemoteContent(widget.remotePath!, widget.projectId!).then((_) {
        if (widget.autoCompile) {
          _compileAndFlash();
        } else if (widget.autoExecute) {
          _connectSerial();
        }
      });
    } else if (widget.autoCompile) {
      _compileAndFlash();
    } else if (widget.autoExecute) {
      _connectSerial();
    }
  }

  @override
  void dispose() {
    _flashClient?.close();
    _webStreamSub?.cancel();
    _webStreamClient?.close();
    _serialSubscription?.cancel();
    _serialReader?.close();
    _serialPort?.dispose();
    _serialScrollController.dispose();
    super.dispose();
  }

  // Which button opened this page — drives both the AppBar label and whether
  // the manual Execute button is shown (Run already auto-flashes on open, so
  // showing it there too was a redundant, confusing second control).
  String get _modeLabel {
    if (widget.viewOnly) return 'View';
    if (widget.autoCompile) return 'Run';
    return 'Edit';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('$_modeLabel: ${widget.fileName}'),
      ),
      body: Column(
        children: [
          Expanded(
            flex: widget.viewOnly ? 1 : 3,
            child: Container(
              color: Colors.grey.shade900,
              padding: const EdgeInsets.all(8.0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: TextField(
                      controller: _codeController,
                      readOnly: _loadingRemote || widget.viewOnly,
                      maxLines: null,
                      style: const TextStyle(
                        color: Colors.greenAccent,
                        fontFamily: 'monospace',
                      ),
                      decoration:
                          const InputDecoration(border: InputBorder.none),
                    ),
                  ),
                  if (widget.board != null || widget.port != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 8.0),
                      child: Text(
                        'Board: ${widget.board ?? 'None'} ‧ Port: ${widget.port ?? 'None'}',
                        style: const TextStyle(
                            color: Colors.white54, fontSize: 11),
                      ),
                    ),
                  // Run already fetched from GitHub and auto-flashed on open —
                  // a manual Execute button there would just be a confusing
                  // second trigger. Edit is the only mode where you press it
                  // yourself, after changing the code above.
                  if (!widget.viewOnly && !widget.autoCompile) _executeBar(),
                ],
              ),
            ),
          ),
          if (!widget.viewOnly) ...[
            const Divider(height: 1, color: Colors.black),
            Expanded(flex: 2, child: _terminalPanel()),
          ],
        ],
      ),
    );
  }

  // A single, unmistakable action for "compile this (edited) code and dump it
  // to the hardware" — deliberately placed here rather than as a small AppBar
  // icon, since that corner is where Flutter's debug banner ribbon sits and
  // effectively hides it. Whatever is currently in the editor is sent as-is;
  // nothing is written back to the project or GitHub.
  Widget _executeBar() {
    return Padding(
      padding: const EdgeInsets.only(top: 10.0),
      child: Row(
        children: [
          ElevatedButton.icon(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF06D6A0),
              foregroundColor: Colors.black,
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
            ),
            icon: isCompiling
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                        strokeWidth: 2, color: Colors.black),
                  )
                : const Icon(Icons.bolt_rounded),
            label: Text(
                isCompiling ? 'Executing…' : 'Execute (Dump to Hardware)',
                style: const TextStyle(fontWeight: FontWeight.w700)),
            onPressed: isCompiling ? null : _compileAndFlash,
          ),
          const SizedBox(width: 12),
          const Expanded(
            child: Text(
              'Compiles the code exactly as it appears above and flashes it now — '
              'edits here are never saved to the project or GitHub.',
              style: TextStyle(color: Colors.white38, fontSize: 11),
            ),
          ),
        ],
      ),
    );
  }

  // ── Professional-looking serial terminal ────────────────────────────────────
  // Title bar (status dot + Clear/Copy) + a compact, self-scrolling controls
  // section + a bounded, color-coded log view — mirrors a real terminal window
  // instead of one giant unstyled text blob.
  Widget _terminalPanel() {
    return Container(
      width: double.infinity,
      color: const Color(0xFF0B0F14),
      child: Column(
        children: [
          _terminalTitleBar(),
          const Divider(height: 1, color: Colors.white12),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 0),
              child: _terminalControls(),
            ),
          ),
          const Divider(height: 1, color: Colors.white12),
          Expanded(child: _terminalLogView()),
        ],
      ),
    );
  }

  Widget _terminalTitleBar() {
    final (dotColor, statusLabel) = _portConnecting
        ? (Colors.amberAccent, 'Connecting…')
        : _portOpen
            ? (Colors.greenAccent, 'Connected')
            : (Colors.white24, 'Disconnected');

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      color: const Color(0xFF11161D),
      child: Row(
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: dotColor,
              boxShadow: [
                BoxShadow(color: dotColor.withValues(alpha: .6), blurRadius: 6)
              ],
            ),
          ),
          const SizedBox(width: 8),
          const Text('Serial Monitor',
              style: TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.w700,
                  fontSize: 13)),
          const SizedBox(width: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            decoration: BoxDecoration(
              color: dotColor.withValues(alpha: .12),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: dotColor.withValues(alpha: .35)),
            ),
            child: Text(statusLabel,
                style: TextStyle(
                    color: dotColor,
                    fontSize: 10,
                    fontWeight: FontWeight.w700)),
          ),
          const Spacer(),
          IconButton(
            icon: const Icon(Icons.copy_all_rounded,
                size: 16, color: Colors.white38),
            tooltip: 'Copy log',
            visualDensity: VisualDensity.compact,
            onPressed: _logs.isEmpty ? null : _copyLogs,
          ),
          IconButton(
            icon: const Icon(Icons.delete_sweep_rounded,
                size: 16, color: Colors.white38),
            tooltip: 'Clear log',
            visualDensity: VisualDensity.compact,
            onPressed: _logs.isEmpty ? null : _clearLogs,
          ),
        ],
      ),
    );
  }

  Widget _terminalControls() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (isCompiling)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Row(
              children: [
                Expanded(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value:
                          _flashPercent == null ? null : _flashPercent! / 100,
                      minHeight: 6,
                      backgroundColor: Colors.white12,
                      valueColor:
                          const AlwaysStoppedAnimation(Colors.greenAccent),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Text('${_flashPercent ?? 0}%',
                    style: const TextStyle(
                        color: Colors.greenAccent,
                        fontSize: 12,
                        fontWeight: FontWeight.w700)),
              ],
            ),
          ),
        if (!_serialAvailable)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            margin: const EdgeInsets.only(bottom: 10),
            decoration: BoxDecoration(
              color: Colors.blueAccent.withValues(alpha: .08),
              borderRadius: BorderRadius.circular(8),
              border:
                  Border.all(color: Colors.blueAccent.withValues(alpha: .3)),
            ),
            child: const Text(
              'Web build: live serial data is read through the backend '
              '(requires the backend running and the board connected by USB).',
              style: TextStyle(color: Colors.lightBlueAccent, fontSize: 12),
            ),
          ),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            ElevatedButton.icon(
              icon: const Icon(Icons.sensors_rounded, size: 15),
              style: ElevatedButton.styleFrom(
                visualDensity: VisualDensity.compact,
                backgroundColor: const Color(0xFF1B2836),
                foregroundColor: Colors.lightBlueAccent,
              ),
              onPressed: _portOpen || _portConnecting ? null : _connectSerial,
              label: Text(_flashComplete && !_portOpen
                  ? 'Read Live Sensor Data'
                  : 'Connect'),
            ),
            ElevatedButton.icon(
              icon: const Icon(Icons.link_off_rounded, size: 15),
              style: ElevatedButton.styleFrom(
                visualDensity: VisualDensity.compact,
                backgroundColor: const Color(0xFF241A1A),
                foregroundColor: Colors.redAccent,
              ),
              onPressed: _portOpen ? _disconnectSerial : null,
              label: const Text('Disconnect'),
            ),
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                visualDensity: VisualDensity.compact,
                backgroundColor:
                    _sensorRunning ? Colors.redAccent : Colors.green,
                foregroundColor: Colors.white,
              ),
              icon: _controlLoading
                  ? const SizedBox(
                      width: 13,
                      height: 13,
                      child: CircularProgressIndicator(
                          strokeWidth: 2, color: Colors.white),
                    )
                  : Icon(_sensorRunning ? Icons.stop : Icons.play_arrow,
                      size: 15),
              label: Text(_sensorRunning ? 'Stop' : 'Execute'),
              onPressed: (_esp32Ip == null || _controlLoading)
                  ? null
                  : _toggleSensorExecution,
            ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          _esp32Ip != null
              ? 'ESP32: $_esp32Ip  ‧  Sensors: ${_sensorRunning ? "RUNNING" : "STOPPED"}'
              : 'Waiting for ESP32 IP from serial output to enable Execute...',
          style: TextStyle(
            color: _esp32Ip != null
                ? (_sensorRunning ? Colors.greenAccent : Colors.white54)
                : Colors.white38,
            fontSize: 11,
          ),
        ),
        const SizedBox(height: 8),
        _liveReadingsPanel(),
        const SizedBox(height: 8),
      ],
    );
  }

  Widget _terminalLogView() {
    if (_logs.isEmpty) {
      return const Center(
        child: Text('No output yet.',
            style: TextStyle(color: Colors.white24, fontSize: 12)),
      );
    }
    return ListView.builder(
      controller: _serialScrollController,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      itemCount: _logs.length,
      itemBuilder: (context, index) => _logRow(_logs[index], index),
    );
  }

  Widget _logRow(_LogEntry entry, int index) {
    final (color, tag) = switch (entry.level) {
      _LogLevel.system => (Colors.purpleAccent, 'SYS'),
      _LogLevel.info => (Colors.lightBlueAccent, 'INFO'),
      _LogLevel.success => (Colors.greenAccent, 'OK'),
      _LogLevel.warn => (Colors.amberAccent, 'WARN'),
      _LogLevel.error => (Colors.redAccent, 'ERR'),
      _LogLevel.data => (Colors.white70, null),
    };

    return Container(
      color: index.isOdd
          ? Colors.white.withValues(alpha: .015)
          : Colors.transparent,
      padding: const EdgeInsets.symmetric(vertical: 1.5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(_fmtTime(entry.time),
              style: const TextStyle(
                  color: Colors.white24,
                  fontSize: 11,
                  fontFamily: 'monospace')),
          const SizedBox(width: 8),
          if (tag != null) ...[
            SizedBox(
              width: 34,
              child: Text(tag,
                  style: TextStyle(
                      color: color,
                      fontSize: 10,
                      fontWeight: FontWeight.w800,
                      fontFamily: 'monospace')),
            ),
            const SizedBox(width: 4),
          ],
          Expanded(
            child: Text(
              entry.text,
              style: TextStyle(
                  color: color, fontSize: 12.5, fontFamily: 'monospace'),
            ),
          ),
        ],
      ),
    );
  }

  // Live-updating card row showing the latest parsed sensor readings, separate
  // from the raw scrolling serial text below it.
  Widget _liveReadingsPanel() {
    final hasData = _liveMq2 != null ||
        _liveMq3 != null ||
        _liveMq135 != null ||
        _liveTemp != null ||
        _liveHumidity != null;

    if (!hasData) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: .03),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: Colors.white.withValues(alpha: .06)),
        ),
        child: const Text(
          'Waiting for sensor data from ESP32...',
          style: TextStyle(color: Colors.white38, fontSize: 11),
        ),
      );
    }

    final isAlert = _liveStatus == 'ALERT';
    final ageSecs = _lastReadingAt == null
        ? null
        : DateTime.now().difference(_lastReadingAt!).inSeconds;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: (isAlert ? Colors.redAccent : Colors.greenAccent)
            .withValues(alpha: .06),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
            color: (isAlert ? Colors.redAccent : Colors.greenAccent)
                .withValues(alpha: .3)),
      ),
      child: Wrap(
        spacing: 14,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (_liveStatus != null)
            _readingChip('STATUS', _liveStatus!,
                isAlert ? Colors.redAccent : Colors.greenAccent),
          if (_liveTemp != null)
            _readingChip('Temp', '${_liveTemp!.toStringAsFixed(1)} °C',
                Colors.orangeAccent),
          if (_liveHumidity != null)
            _readingChip('Humidity', '${_liveHumidity!.toStringAsFixed(1)} %',
                Colors.lightBlueAccent),
          if (_liveMq2 != null)
            _readingChip('MQ2', '$_liveMq2', Colors.purpleAccent),
          if (_liveMq3 != null)
            _readingChip('MQ3', '$_liveMq3', Colors.tealAccent),
          if (_liveMq135 != null)
            _readingChip('MQ135', '$_liveMq135', Colors.amberAccent),
          if (_lastHttpCode != null)
            _readingChip(
                'Server',
                '$_lastHttpCode',
                (_lastHttpCode! >= 200 && _lastHttpCode! < 300)
                    ? Colors.greenAccent
                    : Colors.redAccent),
          if (ageSecs != null)
            Text('updated ${ageSecs}s ago',
                style: const TextStyle(color: Colors.white30, fontSize: 10)),
        ],
      ),
    );
  }

  Widget _readingChip(String label, String value, Color color) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(label, style: const TextStyle(color: Colors.white38, fontSize: 9)),
        Text(value,
            style: TextStyle(
                color: color, fontSize: 13, fontWeight: FontWeight.w700)),
      ],
    );
  }
}
