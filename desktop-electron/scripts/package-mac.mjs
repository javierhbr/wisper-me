import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { createReadStream } from 'node:fs';
import { access } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { packager } from '@electron/packager';
import model from '../src/whisper-model.json' with { type: 'json' };

const project = path.resolve(import.meta.dirname, '..');
const runtime = path.resolve(project, '../desktop/runtime');
const assets = path.join(project, '.whisper-build/assets');
const models = path.join(project, 'models');
const modelFile = path.join(models, model.filename);
const modelFiles = [
  modelFile,
  path.join(models, 'OpenAI-Whisper-LICENSE'),
  path.join(assets, 'whisper-cli'),
  path.join(assets, 'whisper.cpp-LICENSE'),
];
try {
  await Promise.all(modelFiles.map((file) => access(file)));
  const modelHash = createHash('sha256');
  for await (const chunk of createReadStream(modelFile)) modelHash.update(chunk);
  if (modelHash.digest('hex') !== model.sha256) {
    throw new Error('Whisper Small FP16 SHA-256 mismatch.');
  }
} catch (error) {
  throw new Error('Run git lfs pull and npm run setup:whisper before packaging the offline model.', { cause: error });
}

const [output] = await packager({
  dir: project,
  out: path.join(project, 'dist'),
  platform: 'darwin',
  arch: 'arm64',
  appBundleId: 'com.wisprm.electron',
  icon: path.join(project, 'src/assets/AppIcon.icns'),
  osxSign: {
    identity: '-',
    identityValidation: false,
    optionsForFile: () => ({ hardenedRuntime: false }),
  },
  usageDescription: {
    Microphone: 'wisprM uses the microphone to record audio for local transcription.',
  },
  extraResource: [...modelFiles, path.join(runtime, 'audio_pipeline.py'), path.join(project, 'src/whisper_worker.py')],
  ignore: [/^\/(?:scripts|models|\.whisper-build)(?:\/|$)/],
  overwrite: true,
});

execFileSync('/usr/bin/codesign', ['--verify', '--deep', '--strict', path.join(output, 'wisprM Electron.app')], { stdio: 'inherit' });
