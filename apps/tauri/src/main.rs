#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use std::sync::Mutex;
use std::time::Instant;

struct BenchInner {
    start: Instant,
    batch_start_ns: u128,
    total_start_ns: u128,
    total_end_ns: u128,
    batches: u32,
    batch_size: u32,
    warmup: u32,
    batch_rtt_us: Vec<f64>,
    result_path: String,
}

struct BenchState(Mutex<BenchInner>);

#[tauri::command]
fn ping() -> &'static str {
    "pong"
}

#[tauri::command]
fn bench_config(state: tauri::State<'_, BenchState>) -> Option<(u32, u32, u32)> {
    let inner = state.0.lock().ok()?;
    if inner.result_path.is_empty() {
        None
    } else {
        Some((inner.batches, inner.batch_size, inner.warmup))
    }
}

#[tauri::command]
fn bench_batch_start(state: tauri::State<'_, BenchState>) -> &'static str {
    if let Ok(mut inner) = state.0.lock() {
        let now_ns = inner.start.elapsed().as_nanos();
        if inner.total_start_ns == 0 {
            inner.total_start_ns = now_ns;
        }
        inner.batch_start_ns = now_ns;
    }
    "ok"
}

#[tauri::command]
fn bench_batch_end(state: tauri::State<'_, BenchState>) -> &'static str {
    if let Ok(mut inner) = state.0.lock() {
        let now_ns = inner.start.elapsed().as_nanos();
        inner.total_end_ns = now_ns;
        let dt_ns = now_ns.saturating_sub(inner.batch_start_ns);
        let rtt_us = (dt_ns as f64) / (1000.0 * (inner.batch_size as f64));
        inner.batch_rtt_us.push(rtt_us);
    }
    "ok"
}

#[tauri::command]
fn bench_done(
    app: tauri::AppHandle,
    state: tauri::State<'_, BenchState>,
    status: String,
) -> &'static str {
    if let Ok(inner) = state.0.lock() {
        if !inner.result_path.is_empty() {
            let total_calls = inner.batches * inner.batch_size;
            let total_ns = inner.total_end_ns.saturating_sub(inner.total_start_ns);
            let elapsed_ms = (total_ns as f64) / 1_000_000.0;
            let ops_per_sec = if elapsed_ms > 0.0 {
                (total_calls as f64) * 1000.0 / elapsed_ms
            } else {
                0.0
            };
            let samples: Vec<String> = inner
                .batch_rtt_us
                .iter()
                .map(|v| format!("{v:.3}"))
                .collect();
            let escaped_status = status.replace('\\', "\\\\").replace('"', "\\\"");
            let json = format!(
                "{{\n  \"status\": \"{escaped_status}\",\n  \"batches\": {},\n  \"batch_size\": {},\n  \"iterations\": {},\n  \"warmup\": {},\n  \"elapsed_ms\": {elapsed_ms:.3},\n  \"ops_per_sec\": {ops_per_sec:.1},\n  \"batch_rtt_us\": [{}]\n}}\n",
                inner.batches,
                inner.batch_size,
                total_calls,
                inner.warmup,
                samples.join(", ")
            );
            let _ = std::fs::write(&inner.result_path, json);
        }
    }
    app.exit(0);
    "ok"
}

fn env_u32(key: &str, default: u32) -> u32 {
    std::env::var(key)
        .ok()
        .and_then(|v| v.trim().parse::<u32>().ok())
        .filter(|&v| v > 0)
        .unwrap_or(default)
}

fn main() {
    let result_path = std::env::var("BENCH_RESULT_PATH").unwrap_or_default();
    let batches = env_u32("BENCH_BATCHES", 50);
    let batch_size = env_u32("BENCH_BATCH_SIZE", 100);
    let warmup = env_u32("BENCH_WARMUP", 100);
    let state = BenchState(Mutex::new(BenchInner {
        start: Instant::now(),
        batch_start_ns: 0,
        total_start_ns: 0,
        total_end_ns: 0,
        batches,
        batch_size,
        warmup,
        batch_rtt_us: Vec::with_capacity(batches as usize),
        result_path,
    }));

    tauri::Builder::default()
        .manage(state)
        .invoke_handler(tauri::generate_handler![
            ping,
            bench_config,
            bench_batch_start,
            bench_batch_end,
            bench_done
        ])
        .run(tauri::generate_context!())
        .expect("error while running tauri benchmark application");
}
