const { spawn } = require('node:child_process');
const { constants } = require('node:fs');
const { access, mkdtemp, rm, stat } = require('node:fs/promises');
const { homedir } = require('node:os');
const path = require('node:path');
const model = require('./whisper-model.json');

const runtime = path.join(homedir(), 'Library', 'Application Support', 'wisprM', 'runtime');
const python = path.join(runtime, 'bin', 'python3');
const maxTranscriptBytes = 800_000;

class WhisperRuntime {
  child = null;
  busy = false;

  constructor({ recordingsDirectory, assetsDirectory, modelDirectory, decoderDirectory, workerScript }) {
    this.recordingsDirectory = recordingsDirectory;
    this.decoderDirectory = decoderDirectory;
    this.workerScript = workerScript;
    this.binary = path.join(assetsDirectory, 'whisper-cli');
    this.model = path.join(modelDirectory, model.filename);
  }

  async checkModel() {
    const file = await stat(this.model).catch((error) => {
      if (error.code !== 'ENOENT') throw error;
      return null;
    });
    if (!file?.isFile() || file.size !== model.bytes) {
      throw new Error('Whisper Small weights are missing or incomplete. Run git lfs pull from the repository.');
    }
    try {
      await access(this.binary, constants.X_OK);
    } catch {
      throw new Error('The Whisper executable is missing. Run npm run setup:whisper in desktop-electron.');
    }
  }

  async transcribe(audio, language) {
    if (this.busy) throw new Error('A transcription is already running.');
    if (process.platform !== 'darwin' || process.arch !== 'arm64') {
      throw new Error('The bundled Whisper runtime requires Apple Silicon macOS.');
    }
    this.busy = true;
    let workspace;
    try {
      await this.checkModel();
      try {
        await access(python, constants.X_OK);
        await access(path.join(runtime, 'bin', 'ffmpeg'), constants.X_OK);
      } catch {
        throw new Error('Install the desktop audio decoder with make -C desktop setup-runtime from the repository root.');
      }
      workspace = await mkdtemp(path.join(this.recordingsDirectory, 'whisper-'));
      return await this.run(audio, language, workspace);
    } finally {
      this.busy = false;
      if (workspace) await rm(workspace, { recursive: true, force: true });
    }
  }

  run(audio, language, workspace) {
    const child = spawn(python, [
      '-B', this.workerScript, this.binary, this.model, audio, language, workspace,
    ], {
      detached: true,
      stdio: ['ignore', 'pipe', 'pipe'],
      env: { ...process.env, PYTHONPATH: this.decoderDirectory },
    });
    this.child = child;
    return new Promise((resolve, reject) => {
      const output = [];
      let outputBytes = 0;
      let stderr = '';
      let failure;
      const fail = (error) => {
        failure ??= error;
        this.stop();
      };
      const watchdog = setTimeout(() => fail(new Error('Local transcription timed out.')), 5 * 60_000);
      child.stdout.on('data', (chunk) => {
        outputBytes += chunk.length;
        if (outputBytes > maxTranscriptBytes) {
          fail(new Error('The transcript is too large.'));
        } else {
          output.push(chunk);
        }
      });
      child.stderr.setEncoding('utf8');
      child.stderr.on('data', (chunk) => { stderr = (stderr + chunk).slice(0, 2048); });
      child.once('error', fail);
      child.once('close', (code) => {
        clearTimeout(watchdog);
        this.child = null;
        if (failure) reject(failure);
        else if (code !== 0) reject(new Error(stderr.trim() || 'Local transcription stopped.'));
        else resolve(Buffer.concat(output).toString('utf8').trim());
      });
    });
  }

  stop() {
    if (!this.child?.pid) return;
    // The Python worker, decoder and whisper-cli inherit the same process group.
    try {
      process.kill(-this.child.pid, 'SIGKILL');
    } catch (error) {
      if (error.code !== 'ESRCH') console.error(error.message);
    }
  }
}

module.exports = { WhisperRuntime };
