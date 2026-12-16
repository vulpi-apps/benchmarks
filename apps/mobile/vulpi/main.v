module main

import os
import vulpi.capabilities
import vulpi.ipc
import vulpi.runtime

const bench_window = 'main'
const bench_origin = 'vulpi://app'

const bench_html = '<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>Vulpi Mobile Benchmark</title>
</head>
<body>
<main>
  <h1>Vulpi Mobile Benchmark</h1>
  <p id="status">ready</p>
</main>
<script>
window.addEventListener("load", async function () {
  var el = document.getElementById("status");
  try {
    var res = await window.__vulpi__.invoke("ping", {});
    if (el) el.textContent = String(res);
  } catch (err) {
    if (el) el.textContent = "error";
  }
});
</script>
</body>
</html>'

fn build_permissions() capabilities.PermissionSet {
	mut perms := capabilities.new_permission_set()
	perms.grant(capabilities.Capability{
		window:  bench_window
		command: 'ping'
		scopes:  [bench_origin, 'vulpi://']
	})
	return perms
}

fn main() {
	is_smoke := '--smoke' in os.args || os.getenv('VULPI_HEADLESS_SMOKE') == '1'
	perms := build_permissions()
	mut wb := runtime.new_webview_backend(runtime.WebviewBackendConfig{
		window_name:                bench_window
		url:                        '${bench_origin}/index.html'
		origin:                     bench_origin
		app_id:                     'dev.vulpi.mobilebench'
		perms:                      perms
		visible:                    !is_smoke
		exit_on_last_window_closed: true
		assets:                     {
			'index.html': bench_html.bytes()
		}
	}) or {
		eprintln(err.msg())
		exit(1)
	}
	wb.grant_capability(capabilities.Capability{
		window:  bench_window
		command: 'ping'
		scopes:  [bench_origin, 'vulpi://']
	})
	wb.register_command('ping', fn (_ ipc.Message) !string {
		return 'pong'
	})
	mut app := runtime.new_app(runtime.AppConfig{
		name:   'Vulpi Mobile Benchmark'
		title:  'Vulpi Mobile Benchmark'
		width:  420
		height: 840
	}, wb) or {
		eprintln(err.msg())
		exit(1)
	}
	app.register_command_handler('ping', fn (_ string) !string {
		return 'pong'
	}) or {
		eprintln(err.msg())
		exit(1)
	}
	app.run() or {
		eprintln(err.msg())
		exit(1)
	}
	if is_smoke {
		res := app.dispatch_command('ping', '') or {
			eprintln(err.msg())
			exit(1)
		}
		app.shutdown() or {}
		println('vulpi-mobile-bench: smoke=${res}')
		return
	}
	wb.run() or {
		eprintln(err.msg())
		exit(1)
	}
}
