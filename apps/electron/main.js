const { app, BrowserWindow, ipcMain } = require("electron");
const path = require("path");

function createWindow() {
	const win = new BrowserWindow({
		width: 800,
		height: 600,
		title: "Vulpi Benchmark",
		show: true,
		webPreferences: {
			preload: path.join(__dirname, "preload.js"),
			contextIsolation: true,
			nodeIntegration: false,
		},
	});

	const iters = Number(process.env.BENCH_IPC_ITERS || "0");
	const warmup = Number(process.env.BENCH_IPC_WARMUP || "100");
	if (iters > 0) {
		win.loadFile(path.join(__dirname, "index.html"), {
			search: `iters=${iters}&warmup=${warmup}`,
		});
	} else {
		win.loadFile(path.join(__dirname, "index.html"));
	}

	if (process.env.BENCH_AUTO_EXIT === "1") {
		win.webContents.once("did-finish-load", () => {
			app.quit();
		});
	}
}

ipcMain.handle("ping", () => "pong");

ipcMain.on("bench:done", (_event, summary) => {
	if (process.env.BENCH_RESULT_PATH) {
		const fs = require("fs");
		fs.writeFileSync(process.env.BENCH_RESULT_PATH, JSON.stringify(summary));
	}
	app.quit();
});

app.whenReady().then(createWindow);
app.on("window-all-closed", () => app.quit());
