const { contextBridge, ipcRenderer } = require("electron");

contextBridge.exposeInMainWorld("bench", {
	ping: () => ipcRenderer.invoke("ping"),
	done: (summary) => ipcRenderer.send("bench:done", summary),
});
