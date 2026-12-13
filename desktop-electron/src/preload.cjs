const { contextBridge, ipcRenderer } = require('electron');

contextBridge.exposeInMainWorld('wispr', {
  transcribeRecording: (audio, language) => ipcRenderer.invoke('dictation:recording', audio, language),
  importAudio: (language) => ipcRenderer.invoke('dictation:import', language),
  copyText: (text) => ipcRenderer.invoke('dictation:copy', text),
  appInfo: () => ipcRenderer.invoke('dictation:app-info'),
  checkModel: () => ipcRenderer.invoke('dictation:check-model'),
  onShortcut: (callback) => ipcRenderer.on('dictation:shortcut', () => callback()),
  updateIndicator: (snapshot) => ipcRenderer.send('dictation:indicator-state', snapshot),
  onIndicatorAction: (callback) => ipcRenderer.on('dictation:indicator-action', (_event, action) => callback(action)),
});
