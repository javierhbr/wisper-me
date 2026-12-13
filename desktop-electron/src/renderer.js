'use strict';

const recordButton = document.getElementById('record');
const recordLabel = document.getElementById('record-label');
const importButton = document.getElementById('import');
const copyButton = document.getElementById('copy');
const output = document.getElementById('output');
const language = document.getElementById('language');
const status = document.getElementById('status');
const timer = document.getElementById('timer');
const shortcut = document.getElementById('shortcut');
const phase = document.getElementById('phase');
const wordCount = document.getElementById('word-count');
const originalButton = document.getElementById('original');
const modelIndicator = document.getElementById('model-indicator');
const modelDetail = document.getElementById('model-detail');
const checkModelButton = document.getElementById('check-model');
const keepHistory = document.getElementById('keep-history');
const pageButtons = document.querySelectorAll('nav [data-page]');
const maxDurationMs = 3 * 60_000;
const phases = {
  idle: 'Ready when you are',
  starting: 'Opening microphone',
  recording: 'Listening',
  working: 'Transcribing',
};
const history = [];
let state = 'idle';
let activeCapture;
let rawText = '';
let editedText = '';
let showingOriginal = false;

function selectPage(page) {
  for (const button of pageButtons) {
    const selected = button.dataset.page === page;
    document.getElementById(button.dataset.page).hidden = !selected;
    if (selected) {
      button.setAttribute('aria-current', 'page');
      document.getElementById('breadcrumb').textContent = button.textContent.trim();
    } else {
      button.removeAttribute('aria-current');
    }
  }
}

function updateTranscriptControls() {
  const count = output.value.match(/\S+/g)?.length ?? 0;
  wordCount.textContent = count === 1 ? '1 word' : `${count} words`;
  output.readOnly = state !== 'idle' || showingOriginal;
  copyButton.disabled = count === 0;
  originalButton.hidden = !rawText;
  originalButton.disabled = state !== 'idle';
  originalButton.textContent = showingOriginal ? 'Show edited' : 'Show original';
}

function setState(next, message, error = false) {
  if (state === 'recording' && next !== 'recording') window.wispr.updateIndicator(null);
  state = next;
  status.textContent = message;
  status.toggleAttribute('data-error', error);
  const recording = state === 'recording';
  recordButton.disabled = state !== 'idle' && !recording;
  recordLabel.textContent = recording ? 'Finish dictation' : 'Start dictation';
  recordButton.toggleAttribute('data-recording', recording);
  importButton.disabled = language.disabled = state !== 'idle';
  phase.textContent = phases[state];
  timer.hidden = !recording;
  wordCount.hidden = recording;
  output.placeholder = recording ? 'Go on. We’re listening.' : state === 'working'
    ? 'Your words are on their way…' : 'Your next good thought starts here.';
  updateTranscriptControls();
}

function errorMessage(error) {
  return error.message.replace(/^Error invoking remote method '[^']+': Error: /, '');
}

function showError(error) {
  setState('idle', errorMessage(error), true);
}

function markModelReady() {
  modelIndicator.textContent = 'Local model ready';
  modelDetail.textContent = 'OpenAI Whisper Small · FP16 GGML · Available offline';
}

async function checkModel() {
  checkModelButton.disabled = true;
  try {
    await window.wispr.checkModel();
    markModelReady();
  } catch (error) {
    modelIndicator.textContent = 'Local model unavailable';
    modelDetail.textContent = errorMessage(error);
  } finally {
    checkModelButton.disabled = false;
  }
}

function renderHistory() {
  document.getElementById('history-empty').hidden = history.length > 0;
  document.getElementById('history-title').textContent = keepHistory.checked ? 'A clean page.' : 'Your history is private. And optional.';
  document.getElementById('history-note').textContent = keepHistory.checked ? 'Your next dictation will appear here.' : 'Enable session history in Settings to keep your last 30 dictations while the app is open.';
  document.getElementById('open-settings').hidden = keepHistory.checked;
  document.getElementById('history-list').replaceChildren(...history.map((text) => {
    const item = document.createElement('li');
    item.textContent = text;
    return item;
  }));
}

function showTranscript(text) {
  markModelReady();
  if (text) {
    rawText = editedText = text;
    showingOriginal = false;
    output.value = text;
    if (keepHistory.checked) {
      history.unshift(text);
      if (history.length > 30) history.pop();
      renderHistory();
    }
    setState('idle', 'Copied to clipboard. Paste anywhere with Command–V.');
  } else {
    setState('idle', 'No speech was detected.');
  }
}

function stopRecording(cancelled = false) {
  if (state !== 'recording' || activeCapture?.recorder.state !== 'recording') return;
  activeCapture.cancelled = cancelled;
  setState('working', cancelled ? 'Discarding recording…' : 'Transcribing locally with Whisper Small…');
  activeCapture.recorder.stop();
}

function createMeter(stream) {
  let context;
  try {
    context = new AudioContext();
    const analyser = context.createAnalyser();
    context.createMediaStreamSource(stream).connect(analyser);
    const samples = new Float32Array(analyser.fftSize);
    context.resume().catch(() => {});
    return {
      read() {
        analyser.getFloatTimeDomainData(samples);
        const rms = Math.sqrt(samples.reduce((sum, sample) => sum + sample * sample, 0) / samples.length);
        const decibels = 20 * Math.log10(rms);
        return Math.max(0, Math.min(1, (decibels + 52) / 40));
      },
      close: () => context.close().catch(() => {}),
    };
  } catch {
    context?.close().catch(() => {});
    return { read: () => 0, close: () => {} };
  }
}

async function toggleRecording() {
  if (state === 'recording') {
    stopRecording();
    return;
  }
  if (state !== 'idle') return;
  selectPage('dictate');
  setState('starting', 'Waiting for microphone access…');
  let stream;
  try {
    stream = await navigator.mediaDevices.getUserMedia({ audio: true });
    const capture = new MediaRecorder(stream, { mimeType: 'audio/webm;codecs=opus', audioBitsPerSecond: 64_000 });
    const session = { recorder: capture, cancelled: false };
    const chunks = [];
    const selectedLanguage = language.value;
    let failed = false;
    capture.ondataavailable = (event) => {
      if (event.data.size) chunks.push(event.data);
    };
    capture.start(1000);
    activeCapture = session;
    const meter = createMeter(stream);
    const startedAt = performance.now();
    const updateIndicator = () => {
      if (state !== 'recording') return;
      const seconds = Math.min(180, Math.floor((performance.now() - startedAt) / 1000));
      timer.textContent = [Math.floor(seconds / 60), seconds % 60].map((value) => String(value).padStart(2, '0')).join(':');
      window.wispr.updateIndicator({ seconds, level: meter.read() });
    };
    const ticker = setInterval(updateIndicator, 80);
    const limit = setTimeout(() => stopRecording(), maxDurationMs);
    const cleanup = () => {
      clearTimeout(limit);
      clearInterval(ticker);
      meter.close();
      stream.getTracks().forEach((track) => track.stop());
      if (activeCapture === session) activeCapture = null;
    };
    capture.onerror = (event) => {
      failed = true;
      cleanup();
      showError(event.error ?? new Error('Audio recording failed.'));
    };
    capture.onstop = async () => {
      cleanup();
      if (failed) return;
      if (session.cancelled) {
        setState('idle', 'Dictation cancelled.');
        return;
      }
      setState('working', 'Transcribing locally with Whisper Small…');
      try {
        const audio = new Uint8Array(await new Blob(chunks).arrayBuffer());
        showTranscript(await window.wispr.transcribeRecording(audio, selectedLanguage));
      } catch (error) {
        showError(error);
      }
    };
    setState('recording', 'Microphone is recording.');
    updateIndicator();
  } catch (error) {
    stream?.getTracks().forEach((track) => track.stop());
    if (error.name === 'NotAllowedError') {
      showError(new Error('Allow microphone access in System Settings under Privacy & Security → Microphone.'));
    } else {
      showError(error);
    }
  }
}

recordButton.addEventListener('click', toggleRecording);
window.wispr.onShortcut(toggleRecording);
window.wispr.onIndicatorAction((action) => stopRecording(action === 'cancel'));
window.wispr.appInfo().then(({ shortcutAvailable, version }) => {
  shortcut.hidden = shortcutAvailable;
  document.getElementById('version').textContent = `Version ${version}`;
});

for (const button of pageButtons) {
  button.addEventListener('click', () => selectPage(button.dataset.page));
}
document.getElementById('open-settings').addEventListener('click', () => selectPage('settings'));
keepHistory.addEventListener('change', () => {
  if (!keepHistory.checked) history.length = 0;
  renderHistory();
});

checkModelButton.addEventListener('click', checkModel);
if (window.wispr) checkModel();

importButton.addEventListener('click', async () => {
  if (state !== 'idle') return;
  setState('working', 'Choose an audio file to transcribe locally.');
  try {
    const transcript = await window.wispr.importAudio(language.value);
    if (transcript === null) setState('idle', 'Ready to record.');
    else showTranscript(transcript);
  } catch (error) {
    showError(error);
  }
});

output.addEventListener('input', () => {
  editedText = output.value;
  updateTranscriptControls();
});
originalButton.addEventListener('click', () => {
  showingOriginal = !showingOriginal;
  output.value = showingOriginal ? rawText : editedText;
  updateTranscriptControls();
});
copyButton.addEventListener('click', async () => {
  try {
    await window.wispr.copyText(output.value);
    if (state === 'idle') setState('idle', 'Copied to clipboard. Paste anywhere with Command–V.');
  } catch (error) {
    if (state === 'idle') showError(error);
  }
});
