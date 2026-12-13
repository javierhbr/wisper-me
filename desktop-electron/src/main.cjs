const { app, BrowserWindow, clipboard, dialog, globalShortcut, ipcMain, screen, session } = require('electron');
const { mkdtempSync, rmSync } = require('node:fs');
const { mkdtemp, rm, stat, writeFile } = require('node:fs/promises');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const { WhisperRuntime } = require('./runtime.cjs');

const indexFile = path.join(__dirname, 'index.html');
const indexUrl = pathToFileURL(indexFile).href;
const indicatorFile = path.join(__dirname, 'indicator.html');
const indicatorUrl = pathToFileURL(indicatorFile).href;
const indicatorSize = { width: 356, height: 116 };
const appIcon = path.join(__dirname, 'assets', 'AppIcon.png');
const maxAudioBytes = 100 * 1024 * 1024;
const audioExtensions = ['wav', 'caf', 'aiff', 'aif', 'aifc', 'm4a', 'mp4', 'mp3', 'flac', 'ogg', 'opus', 'webm', 'weba', 'aac'];
let mainWindow;
let indicator;
let runtime;
let recordingsDirectory;
let shortcutAvailable = false;
let quitting = false;

function createWindow() {
  mainWindow = new BrowserWindow({
    width: 980,
    height: 760,
    minWidth: 940,
    minHeight: 700,
    titleBarStyle: 'hiddenInset',
    backgroundColor: '#f4f2ea',
    icon: appIcon,
    webPreferences: {
      preload: path.join(__dirname, 'preload.cjs'),
      nodeIntegration: false,
      contextIsolation: true,
      sandbox: true,
      backgroundThrottling: false,
    },
  });
  mainWindow.webContents.setWindowOpenHandler(() => ({ action: 'deny' }));
  mainWindow.webContents.on('will-navigate', (event) => event.preventDefault());
  mainWindow.on('close', (event) => {
    if (process.platform === 'darwin' && !quitting) {
      event.preventDefault();
      mainWindow.hide();
    }
  });
  mainWindow.webContents.on('render-process-gone', () => indicator?.hide());
  mainWindow.on('closed', () => {
    mainWindow = null;
    indicator?.destroy();
  });
  return mainWindow.loadFile(indexFile);
}

function createIndicator() {
  indicator = new BrowserWindow({
    ...indicatorSize,
    type: 'panel',
    show: false,
    frame: false,
    transparent: true,
    alwaysOnTop: true,
    focusable: false,
    resizable: false,
    fullscreenable: false,
    skipTaskbar: true,
    hasShadow: false,
    webPreferences: {
      preload: path.join(__dirname, 'indicator-preload.cjs'),
      nodeIntegration: false,
      contextIsolation: true,
      sandbox: true,
      backgroundThrottling: false,
    },
  });
  indicator.webContents.setWindowOpenHandler(() => ({ action: 'deny' }));
  indicator.webContents.on('will-navigate', (event) => event.preventDefault());
  indicator.webContents.on('render-process-gone', () => indicator?.hide());
  indicator.on('closed', () => { indicator = null; });
  return indicator.loadFile(indicatorFile);
}

function isAppPage(webContents) {
  return webContents && webContents === mainWindow?.webContents && webContents.getURL() === indexUrl;
}

function isMainFrame(event, address) {
  return event.senderFrame?.url === address && !event.senderFrame.parent;
}

function handle(channel, callback) {
  ipcMain.handle(channel, (event, ...args) => {
    if (!isAppPage(event.sender) || !isMainFrame(event, indexUrl)) {
      throw new Error('Invalid dictation request.');
    }
    return callback(...args);
  });
}

function configureIndicator() {
  ipcMain.on('dictation:indicator-state', (event, snapshot) => {
    if (!isAppPage(event.sender) || !isMainFrame(event, indexUrl) || !indicator) return;
    if (snapshot === null) {
      indicator.hide();
      return;
    }
    if (typeof snapshot !== 'object' || !snapshot) return;
    const { seconds, level } = snapshot;
    if (!Number.isInteger(seconds) || seconds < 0 || seconds > 180 || !Number.isFinite(level) || level < 0 || level > 1) return;
    indicator.webContents.send('indicator:meter', { seconds, level, shortcutAvailable });
    if (!indicator.isVisible()) {
      const { workArea } = screen.getDisplayNearestPoint(screen.getCursorScreenPoint());
      indicator.setPosition(
        Math.round(workArea.x + (workArea.width - indicatorSize.width) / 2),
        workArea.y + workArea.height - indicatorSize.height - 17,
      );
      indicator.showInactive();
    }
  });

  ipcMain.on('indicator:action', (event, action) => {
    if (!indicator?.isVisible() || event.sender !== indicator.webContents || !isMainFrame(event, indicatorUrl)) return;
    if (action === 'finish' || action === 'cancel') {
      mainWindow?.webContents.send('dictation:indicator-action', action);
    }
  });
}

function configurePermissions() {
  session.defaultSession.setPermissionCheckHandler((contents, permission, _origin, details) => (
    isAppPage(contents) && permission === 'media' && details.isMainFrame && details.mediaType === 'audio'
  ));
  session.defaultSession.setPermissionRequestHandler((contents, permission, callback, details) => {
    callback(Boolean(isAppPage(contents) && permission === 'media' && details.isMainFrame
      && details.mediaTypes?.length === 1 && details.mediaTypes[0] === 'audio'));
  });
}

async function transcribe(file, language) {
  if (!['auto', 'en', 'es'].includes(language)) throw new Error('Select a language from the list.');
  const text = await runtime.transcribe(file, language);
  if (text) clipboard.writeText(text);
  return text;
}

app.whenReady().then(async () => {
  app.dock?.setIcon(appIcon);
  recordingsDirectory = mkdtempSync(path.join(app.getPath('temp'), 'wisprm-electron-'));
  const resourceDirectory = app.isPackaged ? process.resourcesPath : __dirname;
  runtime = new WhisperRuntime({
    recordingsDirectory,
    workerScript: path.join(resourceDirectory, 'whisper_worker.py'),
    decoderDirectory: app.isPackaged ? process.resourcesPath : path.join(__dirname, '../../desktop/runtime'),
    assetsDirectory: app.isPackaged ? process.resourcesPath : path.join(__dirname, '../.whisper-build/assets'),
    modelDirectory: app.isPackaged ? process.resourcesPath : path.join(__dirname, '../models'),
  });
  configurePermissions();
  configureIndicator();

  handle('dictation:recording', async (audio, language) => {
    if (!(audio instanceof Uint8Array) || audio.byteLength === 0 || audio.byteLength > maxAudioBytes) {
      throw new Error('The recording is empty or exceeds 100 MiB.');
    }
    const directory = await mkdtemp(path.join(recordingsDirectory, 'capture-'));
    const file = path.join(directory, 'recording.webm');
    try {
      await writeFile(file, audio, { mode: 0o600 });
      return await transcribe(file, language);
    } finally {
      await rm(directory, { recursive: true, force: true });
    }
  });

  handle('dictation:import', async (language) => {
    const { canceled, filePaths } = await dialog.showOpenDialog(mainWindow, {
      properties: ['openFile'],
      filters: [{ name: 'Audio files', extensions: audioExtensions }],
    });
    if (canceled) return null;
    const [file] = filePaths;
    const info = await stat(file);
    if (!info.isFile() || info.size === 0 || info.size > maxAudioBytes) {
      throw new Error('Choose a non-empty audio file up to 100 MiB.');
    }
    return transcribe(file, language);
  });

  handle('dictation:copy', (text) => {
    if (typeof text !== 'string' || text.length > 200_000) throw new Error('Transcript is too long to copy.');
    clipboard.writeText(text);
  });
  handle('dictation:app-info', () => ({ shortcutAvailable, version: app.getVersion() }));
  handle('dictation:check-model', () => runtime.checkModel());
  shortcutAvailable = globalShortcut.register('Control+Alt+Space', () => {
    mainWindow?.webContents.send('dictation:shortcut');
  });

  await createIndicator();
  await createWindow();
  app.on('activate', () => mainWindow?.show());
}).catch((error) => {
  dialog.showErrorBox('Could not start wisprM Electron', error.message);
  app.quit();
});

app.on('window-all-closed', () => app.quit());
app.on('before-quit', () => { quitting = true; });
app.on('will-quit', () => {
  globalShortcut.unregisterAll();
  runtime?.stop();
  if (recordingsDirectory) rmSync(recordingsDirectory, { recursive: true, force: true });
});
