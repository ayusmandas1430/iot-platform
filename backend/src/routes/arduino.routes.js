const express = require('express');
const router = express.Router();
const { exec, execFile, spawn } = require('child_process');
const path = require('path');
const fs = require('fs');
const os = require('os');
const { SerialPort } = require('serialport');
const { ReadlineParser } = require('@serialport/parser-readline');
const { fetchFileContent, parseRepo } = require('../services/github.service');
const { findById } = require('../data/projects.store');

// Only one process on the machine can hold a COM port open at a time — the
// Flutter web build has no direct USB/serial access, so this backend opens
// the port on its behalf for "Read Sensor Data" and relays lines over SSE.
// Track the session so a flash (upload) can force it closed first: esptool
// fails with "serial noise/corruption" if this handle is still open.
let activeSerialSession = null;

function closeActiveSerial() {
  if (activeSerialSession) {
    try { activeSerialSession.serial.close(); } catch {}
    try { activeSerialSession.finish(); } catch {}
    activeSerialSession = null;
  }
}

// Returns raw filesystem path — execFile / spawn don't need shell quoting
function resolveArduinoCli() {
  const candidates = [
    'C:\\Program Files\\Arduino CLI\\arduino-cli.exe',
    'C:\\Program Files (x86)\\Arduino CLI\\arduino-cli.exe',
    path.join(process.env.ProgramFiles || '', 'Arduino CLI', 'arduino-cli.exe'),
    path.join(process.env.LOCALAPPDATA || '', 'Programs', 'arduino-cli', 'arduino-cli.exe'),
    '/usr/local/bin/arduino-cli',
    '/usr/bin/arduino-cli',
    '/opt/homebrew/bin/arduino-cli',
  ];
  for (const c of candidates) {
    try { if (fs.existsSync(c)) return c; } catch {}
  }
  return 'arduino-cli';
}
let CLI_PATH = resolveArduinoCli();
console.log('[arduino] CLI resolved to:', CLI_PATH);

// ── Auto-install ──────────────────────────────────────────────────────────────
// If no local arduino-cli.exe was found, download the official release and
// install it under %LOCALAPPDATA%\Programs\arduino-cli (no admin rights
// needed — this is also one of resolveArduinoCli()'s candidate paths, so a
// server restart will find it immediately without re-installing).

function cliWorks(cliPath) {
  return new Promise(resolve => {
    execFile(cliPath, ['version'], { timeout: 8000 }, err => resolve(!err));
  });
}

async function installArduinoCli() {
  const installDir = path.join(process.env.LOCALAPPDATA || os.tmpdir(), 'Programs', 'arduino-cli');
  fs.mkdirSync(installDir, { recursive: true });

  let finalPath;
  if (process.platform === 'win32') {
    finalPath = path.join(installDir, 'arduino-cli.exe');
    const zipUrl = 'https://downloads.arduino.cc/arduino-cli/arduino-cli_latest_Windows_64bit.zip';
    const zipPath = path.join(os.tmpdir(), `arduino-cli-${Date.now()}.zip`);
    await new Promise((resolve, reject) => {
      exec(
        'powershell -NoProfile -Command "' +
          '$ProgressPreference=\'SilentlyContinue\';' +
          `Invoke-WebRequest -Uri '${zipUrl}' -OutFile '${zipPath}' -UseBasicParsing;` +
          `Expand-Archive -Path '${zipPath}' -DestinationPath '${installDir}' -Force"`,
        { timeout: 180000 },
        (err, _stdout, stderr) => (err ? reject(new Error(stderr || err.message)) : resolve()),
      );
    });
    try { fs.unlinkSync(zipPath); } catch {}
  } else {
    finalPath = path.join(installDir, 'arduino-cli');
    await new Promise((resolve, reject) => {
      exec(
        `curl -fsSL https://raw.githubusercontent.com/arduino/arduino-cli/master/install.sh | BINDIR="${installDir}" sh`,
        { timeout: 180000 },
        (err, _stdout, stderr) => (err ? reject(new Error(stderr || err.message)) : resolve()),
      );
    });
  }

  if (!fs.existsSync(finalPath)) {
    throw new Error(`Install completed but binary not found at ${finalPath}`);
  }

  // Fresh install has no board-index cache yet — best effort, don't block install on this.
  await new Promise(resolve => {
    execFile(finalPath, ['config', 'init', '--overwrite'], { timeout: 20000 }, () => {
      execFile(finalPath, ['core', 'update-index'], { timeout: 60000 }, () => resolve());
    });
  });

  return finalPath;
}

let cliReadyPromise = null;

// Ensures CLI_PATH points at a working arduino-cli, installing one first if needed.
// Safe to call from every CLI-dependent route — memoized while an install is in flight.
async function ensureCliReady() {
  if (fs.existsSync(CLI_PATH)) return CLI_PATH;
  if (cliReadyPromise) return cliReadyPromise;

  cliReadyPromise = (async () => {
    if (await cliWorks(CLI_PATH)) return CLI_PATH; // bare 'arduino-cli' resolves via PATH
    console.log('[arduino] arduino-cli not found — auto-installing...');
    const installedPath = await installArduinoCli();
    CLI_PATH = installedPath;
    console.log('[arduino] arduino-cli installed at', CLI_PATH);
    return CLI_PATH;
  })();

  try {
    return await cliReadyPromise;
  } finally {
    cliReadyPromise = null; // allow a retry on the next call if this attempt failed
  }
}

// Helper: run arduino-cli and collect all output (for non-streaming ops)
function runCli(args, { timeout = 60000 } = {}) {
  return new Promise((resolve, reject) => {
    const child = execFile(CLI_PATH, args, { timeout, maxBuffer: 10 * 1024 * 1024 },
      (err, stdout, stderr) => {
        const out = (stdout || '') + (stderr || '');
        resolve({ code: err ? (err.code || 1) : 0, out });
      });
    child.on('error', err => reject(new Error(`Failed to start arduino-cli: ${err.message}`)));
  });
}

const BOARD_FQBN = {
  'Arduino Uno':        'arduino:avr:uno',
  'Arduino Mega 2560':  'arduino:avr:mega:cpu=atmega2560',
  'Arduino Mega':       'arduino:avr:mega:cpu=atmega2560',
  'Arduino Nano':       'arduino:avr:nano',
  'Arduino Nano Every': 'arduino:megaavr:nona4809',
  'ESP32 Dev Module':   'esp32:esp32:esp32',
  'ESP32':              'esp32:esp32:esp32',
  'ESP8266':            'esp8266:esp8266:generic',
  'LOLIN D32':          'esp32:esp32:lolin_d32',
  'NodeMCU':            'esp8266:esp8266:nodemcuv2',
};

// ── Port detection ────────────────────────────────────────────────────────────

function listPortsWindows() {
  return new Promise(resolve => {
    exec(
      'powershell -NoProfile -Command "' +
        'try {' +
          '$r=Get-ItemProperty HKLM:\\HARDWARE\\DEVICEMAP\\SERIALCOMM -EA Stop;' +
          '$p=$r.PSObject.Properties|Where-Object{$_.Name -notlike \'PS*\'}|' +
            'Select-Object @{N=\'port\';E={$_.Value}};' +
          'ConvertTo-Json @($p) -Compress' +
        '} catch { \'[]\' }"',
      { timeout: 6000 },
      (err, stdout) => {
        if (!err && stdout && stdout.trim() !== '[]') {
          try {
            const items = JSON.parse(stdout.trim());
            if (Array.isArray(items) && items.length) {
              const ports = items
                .filter(p => p?.port)
                .map(p => ({ port: String(p.port), label: String(p.port), board: '' }));
              if (ports.length) return resolve(ports);
            }
          } catch {}
        }
        exec(
          'powershell -NoProfile -Command "Get-PnpDevice -Class Ports -Status OK | Select-Object FriendlyName | ConvertTo-Json -Compress"',
          { timeout: 6000 },
          (err2, stdout2) => {
            if (!err2 && stdout2) {
              try {
                const raw = JSON.parse(stdout2.trim());
                const items = Array.isArray(raw) ? raw : [raw];
                const ports = items
                  .map(p => {
                    const fn = p?.FriendlyName || '';
                    const m = fn.match(/\((COM\d+)\)/i);
                    return m ? { port: m[1], label: fn, board: '' } : null;
                  })
                  .filter(Boolean);
                return resolve(ports);
              } catch {}
            }
            resolve([]);
          },
        );
      },
    );
  });
}

function listPortsUnix() {
  return new Promise(resolve => {
    exec(
      'ls /dev/ttyUSB* /dev/ttyACM* /dev/tty.usbserial* /dev/tty.usbmodem* 2>/dev/null',
      (_e, stdout) => {
        const ports = (stdout || '').split('\n').map(p => p.trim()).filter(Boolean)
          .map(p => ({ port: p, label: p, board: '' }));
        resolve(ports);
      },
    );
  });
}

// GET /api/arduino/boards — board names this backend knows how to flash
router.get('/boards', (_req, res) => {
  res.json({ boards: Object.entries(BOARD_FQBN).map(([name, fqbn]) => ({ name, fqbn })) });
});

// GET /api/arduino/ports
router.get('/ports', async (_req, res) => {
  await ensureCliReady().catch(() => {}); // best-effort; native OS listing below is the fallback
  try {
    const { code, out } = await runCli(['board', 'list', '--format', 'json'], { timeout: 12000 });
    if (code === 0 && out) {
      const raw = JSON.parse(out);
      const boards = Array.isArray(raw) ? raw : (raw.detected_ports || []);
      const ports = boards
        .map(p => ({
          port: p.port?.address || p.address,
          label: p.port?.label || p.port?.address || '',
          board: (p.matching_boards || []).map(b => b.name).join(', '),
        }))
        .filter(p => p.port);
      if (ports.length) return res.json({ ports });
    }
  } catch {}
  const ports = await (process.platform === 'win32' ? listPortsWindows() : listPortsUnix());
  res.json({ ports });
});

// GET /api/arduino/diagnose — quick CLI health check (for debugging)
router.get('/diagnose', async (_req, res) => {
  try {
    await ensureCliReady();
    const { code, out } = await runCli(['version'], { timeout: 10000 });
    res.json({ cli: CLI_PATH, code, out });
  } catch (e) {
    res.json({ cli: CLI_PATH, error: e.message });
  }
});

// ── Live serial read (for the Flutter web build, which has no USB access) ────

// GET /api/arduino/serial/stream?port=COM4&baud=115200 — SSE stream of
// {type:'log'|'data'|'error', ...} events, one per line read from the board.
router.get('/serial/stream', (req, res) => {
  const portPath = (req.query.port || '').toString().trim();
  const baudRate = parseInt(req.query.baud, 10) || 115200;
  if (!portPath) {
    return res.status(400).json({ message: 'port is required' });
  }

  // Only one reader per machine — drop whichever session was open before.
  closeActiveSerial();

  res.setHeader('Content-Type', 'text/event-stream');
  res.setHeader('Cache-Control', 'no-cache');
  res.setHeader('X-Accel-Buffering', 'no');
  res.flushHeaders();

  let done = false;
  const send = (type, data) => {
    if (done) return;
    try { res.write(`data: ${JSON.stringify({ type, ...data })}\n\n`); } catch {}
  };
  const finish = () => { if (!done) { done = true; try { res.end(); } catch {} } };

  let serial;
  try {
    serial = new SerialPort({ path: portPath, baudRate });
  } catch (e) {
    send('error', { message: e.message });
    return finish();
  }

  const parser = serial.pipe(new ReadlineParser({ delimiter: '\n' }));
  activeSerialSession = { port: portPath, serial, finish };

  serial.on('open', () => send('log', { message: `Connected to ${portPath}.`, level: 'success' }));
  serial.on('error', err => send('error', { message: err.message }));
  parser.on('data', line => {
    const text = line.trim();
    if (text) send('data', { line: text });
  });

  const cleanup = () => {
    try { serial.close(); } catch {}
    if (activeSerialSession?.serial === serial) activeSerialSession = null;
  };

  req.on('close', () => {
    cleanup();
    finish();
  });
});

// ── Flash: compile + upload ───────────────────────────────────────────────────

// POST /api/arduino/flash — SSE stream of log/progress/missing_libraries/complete/error
router.post('/flash', async (req, res) => {
  const { board, port, code, projectId, remotePath, fileName } = req.body;
  const fqbn = BOARD_FQBN[board] || board || 'arduino:avr:uno';

  // Release the port so esptool doesn't fight the "Read Sensor Data" session for it.
  closeActiveSerial();

  res.setHeader('Content-Type', 'text/event-stream');
  res.setHeader('Cache-Control', 'no-cache');
  res.setHeader('X-Accel-Buffering', 'no');
  res.flushHeaders();

  let done = false;
  const send = (type, data) => {
    if (done) return;
    try { res.write(`data: ${JSON.stringify({ type, ...data })}\n\n`); } catch {}
  };
  const finish = () => { if (!done) { done = true; try { res.end(); } catch {} } };

  try {
    await ensureCliReady();
  } catch (e) {
    send('log', { message: `arduino-cli auto-install failed: ${e.message}`, level: 'error' });
    send('error', { message: `arduino-cli is required to compile/upload and could not be installed automatically: ${e.message}` });
    return finish();
  }

  // Get sketch source
  let sketchCode = (code || '').trim();
  if (!sketchCode && projectId && remotePath) {
    try {
      const project = findById(parseInt(projectId, 10));
      if (!project?.githubRepoUrl) throw new Error('No GitHub repo connected');
      const { owner, repo } = parseRepo(project.githubRepoUrl);
      sketchCode = await fetchFileContent(owner, repo, remotePath);
    } catch (e) {
      send('error', { message: `Cannot fetch file: ${e.message}` });
      return finish();
    }
  }

  if (!sketchCode) {
    send('error', { message: 'No sketch code found. Load the file first.' });
    return finish();
  }

  // Sketch directory — arduino-cli requires dir name == sketch name. Persisted
  // under the backend project (not the OS temp dir) so the exact .ino that was
  // compiled/uploaded is inspectable afterwards; overwritten on the next run.
  const safeName =
    (fileName || 'sketch').replace(/\.ino$/, '').replace(/[^a-zA-Z0-9_-]/g, '_') || 'sketch';
  const compilecodeRoot = path.join(__dirname, '..', '..', 'compilecode');
  const sketchDir = path.join(compilecodeRoot, safeName);
  const buildDir  = path.join(sketchDir, 'build');   // explicit binary dir for compile→upload handoff
  fs.mkdirSync(sketchDir, { recursive: true });
  fs.mkdirSync(buildDir, { recursive: true });
  // Only wipe build/sketch/ (the compiled .ino itself) before every compile —
  // that's the part that goes stale across edits and can produce bogus linker
  // errors like "undefined reference to `delay`" if reused. build/core/ and
  // build/libraries/ are left in place: they don't depend on sketch content,
  // and rebuilding the whole ESP32 core from scratch (~3-4 minutes) on every
  // single attempt is what was actually causing repeated compile timeouts.
  fs.rmSync(path.join(buildDir, 'sketch'), { recursive: true, force: true });
  const inoPath = path.join(sketchDir, `${safeName}.ino`);
  fs.writeFileSync(inoPath, sketchCode, 'utf8');

  console.log(`[arduino] sketch: ${inoPath} (${sketchCode.length} chars)`);

  // compilecode/ persists intentionally (inspectable build output) — nothing to clean up per-run.
  const cleanup = () => {};

  send('log', { message: `Sketch written to ${inoPath}`, level: 'info' });
  send('log', { message: `Compiling ${safeName} for ${board || fqbn}...`, level: 'info' });
  send('log', {
    message: 'First compile after an edit can take a minute or two on ESP32 — this is normal, not stuck.',
    level: 'info',
  });
  send('progress', { percent: 5 });

  // ── Step 1: Compile ─────────────────────────────────────────────────────────
  // execFile passes exe path + args separately — no shell, no space-in-path issues.
  // --verbose ensures arduino-cli always outputs something (even on failure).
  // --build-path writes binary to a known dir so upload can find it regardless of cache
  const compileArgs = ['compile', '--fqbn', fqbn, '--verbose', '--build-path', buildDir, sketchDir];
  console.log('[arduino] execFile compile:', CLI_PATH, ...compileArgs);

  // A cold build-path (first compile ever for this sketch, or right after a
  // timeout wiped core/libraries) rebuilds the whole ESP32 core from scratch,
  // which measured ~230s on this machine — 5 minutes cut that too close.
  // Once core/libraries are cached, retries only recompile the sketch itself
  // and finish in seconds.
  const COMPILE_TIMEOUT_MS = 600000;
  const compileChild = execFile(
    CLI_PATH,
    compileArgs,
    { timeout: COMPILE_TIMEOUT_MS, maxBuffer: 20 * 1024 * 1024 },
    (compileErr, stdout, stderr) => {
      const compileOut = (stdout || '') + (stderr || '');

      // Server-side debug — visible in the nodemon / node terminal
      const exitCode = compileErr ? (compileErr.code || '?') : 0;
      console.log(`[arduino] compile exit=${exitCode} outLen=${compileOut.length}`);
      if (compileOut.length > 0) {
        console.log('[arduino] compile output:\n' + compileOut.substring(0, 3000));
      } else {
        console.log('[arduino] compile output: (empty — arduino-cli produced no output)');
      }

      // Stream every output line to the serial monitor (strip ANSI color codes)
      for (const line of compileOut.split(/\r?\n/).map(stripAnsi).filter(l => l.trim())) {
        const lvl = /error:/i.test(line) ? 'error' : 'warn';
        send('log', { message: line, level: lvl });
      }

      if (compileErr) {
        cleanup();
        // execFile's timeout kills the process rather than letting it exit —
        // that shows up as `killed: true` with no exit code, not a compiler
        // error. Left undetected, this reads to the user like a code problem
        // when it's really just "still building, try again".
        if (compileErr.killed) {
          // The kill can land mid-write of build/core/core.a (the archiver runs
          // throughout the whole build) — leaving a truncated archive that a
          // later compile would trust by timestamp and link against, producing
          // baffling "undefined reference" errors unrelated to any code change.
          // Purge the cached core/library objects so the next attempt does a
          // clean rebuild instead of silently linking corrupt output.
          fs.rmSync(path.join(buildDir, 'core'), { recursive: true, force: true });
          fs.rmSync(path.join(buildDir, 'libraries'), { recursive: true, force: true });
          send('error', {
            message:
              `Compilation timed out after ${COMPILE_TIMEOUT_MS / 1000}s — this is expected on ` +
              'a cold build (first compile, or a bigger edit) for ESP32 with libraries. ' +
              'Click Execute again — it will do a full rebuild.',
          });
          return finish();
        }
        const missing = parseMissingLibs(compileOut);
        if (missing.length) {
          send('missing_libraries', { libraries: missing });
        } else if (/platform not found/i.test(compileOut)) {
          const core = fqbn.split(':').slice(0, 2).join(':');
          send('error', { message: `Board core not installed. Run:\n  arduino-cli core install ${core}` });
        } else {
          send('error', {
            message: compileOut.trim()
              ? 'Compilation failed. See errors above.'
              : `Compilation failed (no output). CLI: ${CLI_PATH}`,
          });
        }
        return finish();
      }

      send('log', { message: 'Compilation successful!', level: 'success' });
      send('log', {
        message: 'Starting upload... (if ESP32 fails to connect, hold BOOT + press EN, then click Execute)',
        level: 'warn',
      });
      send('progress', { percent: 50 });

      if (!port) {
        cleanup();
        send('error', { message: 'No port selected. Connect your board and pick the COM port.' });
        return finish();
      }

      // ── Step 2: Upload ──────────────────────────────────────────────────────
      // --build-path: find the binary from the compile step above (not from cache)
      // --upload-property upload.speed=115200: lower baud rate for stable auto-reset
      const uploadArgs = [
        'upload', '--fqbn', fqbn, '--port', port,
        '--build-path', buildDir,
        '--upload-property', 'upload.speed=115200',
        '--verbose',
        sketchDir,
      ];
      console.log('[arduino] upload spawn:', CLI_PATH, ...uploadArgs);

      const uploadProc = spawn(CLI_PATH, uploadArgs, { shell: false });

      uploadProc.on('error', err => {
        cleanup();
        send('error', { message: `Upload error: ${err.message}` });
        finish();
      });

      let uploadOut = '';
      const handleChunk = data => {
        const msg = stripAnsi(data.toString()).trim();
        if (!msg) return;
        uploadOut += msg + '\n';
        const pct = extractPct(msg);
        if (pct !== null) send('progress', { percent: 50 + Math.floor(pct / 2) });
        if (msg.length < 400) send('log', { message: msg, level: 'info' });
      };

      uploadProc.stdout.on('data', handleChunk);
      uploadProc.stderr.on('data', handleChunk);

      uploadProc.on('close', upCode => {
        cleanup();
        if (upCode !== 0) {
          const isConnectFail = /no serial data received|failed to connect to esp/i.test(uploadOut);
          if (isConnectFail) {
            send('error', {
              message:
                'ESP32 not in download mode. To fix:\n' +
                '  1. Hold the BOOT button on the ESP32\n' +
                '  2. Press + release the EN (reset) button\n' +
                '  3. Release BOOT button\n' +
                '  4. Click Execute within a few seconds',
            });
          } else {
            send('error', { message: 'Upload failed. Verify board type and port, then retry.' });
          }
          return finish();
        }
        send('progress', { percent: 100 });
        send('complete', { message: 'Upload complete! Board is running the new firmware.' });
        finish();
      });
    },
  );

  compileChild.on('error', err => {
    cleanup();
    send('error', { message: `Cannot start arduino-cli: ${err.message}` });
    finish();
  });

  // Do NOT kill or stop anything on req 'close'.
  // Express fires this event when body-parser finishes consuming the JSON body —
  // the underlying socket and SSE response channel are still alive.
  // Killing the compile here is what caused "no output" in earlier versions.
  req.on('close', () => {
    console.log('[arduino] req close fired (body consumed by express.json — compile continues)');
  });
});

// POST /api/arduino/libraries/install
router.post('/libraries/install', async (req, res) => {
  const { library } = req.body;
  if (!library) return res.status(400).json({ message: 'library name required' });
  try {
    const { code, out } = await runCli(['lib', 'install', library], { timeout: 120000 });
    if (code !== 0) return res.json({ success: false, error: out });
    res.json({ success: true, output: out });
  } catch (e) {
    res.json({ success: false, error: e.message });
  }
});

// GET /api/arduino/libraries/search?q=keyword
router.get('/libraries/search', async (req, res) => {
  const q = (req.query.q || '').toString().trim();
  if (!q) return res.json({ libraries: [] });
  try {
    const { out } = await runCli(['lib', 'search', q, '--format', 'json'], { timeout: 30000 });
    const data = JSON.parse(out);
    const libs = (data?.libraries || []).slice(0, 20).map(l => ({
      name: l.name,
      version: l.latest?.version,
      author: l.latest?.author,
      description: l.latest?.sentence,
    }));
    res.json({ libraries: libs });
  } catch {
    res.json({ libraries: [] });
  }
});

// ── Helpers ───────────────────────────────────────────────────────────────────

function parseMissingLibs(output) {
  const found = new Set();
  for (const m of output.matchAll(/fatal error:\s+([^\s:/]+\.h):\s+[Nn]o such file/g)) {
    found.add(m[1].replace(/\.h$/, ''));
  }
  return [...found];
}

function extractPct(text) {
  const m = text.match(/(\d{1,3})\s*%/);
  return m ? Math.min(100, parseInt(m[1], 10)) : null;
}

// Strip ANSI color/control codes arduino-cli emits when output is piped
function stripAnsi(str) {
  return str.replace(/\x1B\[[0-9;]*[mGKHF]/g, '');
}

module.exports = router;
