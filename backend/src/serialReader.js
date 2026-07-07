const { SerialPort } = require('serialport');
const { ReadlineParser } = require('@serialport/parser-readline');

function startSerialReader(port = 'COM3', baudRate = 115200, onData) {
  const serial = new SerialPort({ path: port, baudRate });
  const parser = serial.pipe(new ReadlineParser({ delimiter: '\n' }));

  serial.on('open', () => console.log(`Serial port ${port} opened`));
  serial.on('error', (err) => console.error('Serial error:', err.message));

  parser.on('data', (line) => {
    try {
      const data = JSON.parse(line.trim()); // Arduino should Serial.println(JSON string)
      onData(data);
    } catch (e) {
      console.log('Raw serial line (not JSON):', line);
    }
  });

  return serial;
}

module.exports = { startSerialReader };