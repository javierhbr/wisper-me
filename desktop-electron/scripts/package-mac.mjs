import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { createReadStream } from 'node:fs';
import { access } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { packager } from '@electron/packager';

const project = path.resolve(import.meta.dirname, '..');
const runtime = path.resolve(project, '../desktop/runtime');
const assets = path.join(project, '.whisper-build/assets');
const modelFiles = ['ggml-small.bin', 'whisper-cli', 'OpenAI-Whisper-LICENSE', 'whisper.cpp-LICENSE']
  .map((file) => path.join(assets, file));
try {
  await Promise.all(modelFiles.map((file) => access(file)));
  const modelHash = createHash('sha256');
  for await (const chunk of createReadStream(modelFiles[0])) modelHash.update(chunk);
  if (modelHash.digest('hex') !== '80345e749f165c908a4790f13191894c57bae4681872495cf0f4c302639c8076') {
    throw new Error('Whisper Small FP16 SHA-256 mismatch.');
  }
} catch (error) {
  throw new Error('Run npm run setup:whisper to prepare the offline model before packaging.', { cause: error });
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
  ignore: [/^\/(?:scripts|\.whisper-build)(?:\/|$)/],
  overwrite: true,
});

execFileSync('/usr/bin/codesign', ['--verify', '--deep', '--strict', path.join(output, 'wisprM Electron.app')], { stdio: 'inherit' });
