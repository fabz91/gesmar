'use strict';
// GES - fenêtre « Relève DIAPAR » : réglage des identifiants de l'intranet DIAPAR et état de la relève.
const { contextBridge, ipcRenderer } = require('electron');
contextBridge.exposeInMainWorld('diapar', {
  vue: () => ipcRenderer.invoke('ges:diaparVue'),
  regler: (mag, email, pw) => ipcRenderer.invoke('ges:diaparRegler', mag, email, pw),
  relever: (mag) => ipcRenderer.invoke('ges:diaparRelever', mag),
  dossier: () => ipcRenderer.invoke('ges:diaparDossier'),
  surVue: (f) => ipcRenderer.on('ges:diaparVue', (e, v) => f(v))
});
