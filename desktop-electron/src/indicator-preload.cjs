const { contextBridge, ipcRenderer } = require('electron');

contextBridge.exposeInMainWorld('indicator', {
  finish: () => ipcRenderer.send('indicator:action', 'finish'),
  cancel: () => ipcRenderer.send('indicator:action', 'cancel'),
  onMeter: (callback) => ipcRenderer.on('indicator:meter', (_event, snapshot) => callback(snapshot)),
});
