use std::io::{self, BufRead, Write};
use std::path::PathBuf;
use std::process::ExitCode;
use std::time::Duration;

use anyhow::Result;
use dropbridge_quick_share::{Bridge, Command};
use rqs_lib::{Visibility, RQS};
use serde_json::{json, Value};
use tokio::signal::unix::{signal, SignalKind};
use tokio::sync::{broadcast, mpsc};

fn emit(event: Value) -> Result<()> {
    let mut output = io::stdout().lock();
    serde_json::to_writer(&mut output, &event)?;
    output.write_all(b"\n")?;
    output.flush()?;
    Ok(())
}

fn commands() -> mpsc::Receiver<String> {
    let (tx, rx) = mpsc::channel(8);
    // A Tokio stdin read can keep runtime shutdown blocked while the parent
    // still holds the pipe open after writing "quit".
    std::thread::spawn(move || {
        for line in io::stdin().lock().lines().map_while(Result::ok) {
            if tx.blocking_send(line).is_err() {
                break;
            }
        }
    });
    rx
}

async fn serve(service: &mut RQS) -> Result<()> {
    let mut terminate = signal(SignalKind::terminate())?;
    let mut interrupt = signal(SignalKind::interrupt())?;
    let mut messages = service.message_sender.subscribe();
    let transport = service.run().await?;
    let (peers, mut discoveries) = broadcast::channel(64);
    service.discovery(peers)?;
    let mut bridge = Bridge::new(transport, service.message_sender.clone());
    let mut input = commands();
    let mut tick = tokio::time::interval(Duration::from_secs(1));
    emit(json!({"type":"ready"}))?;
    emit(json!({"type":"peers","peers":[]}))?;
    loop {
        let event = tokio::select! {
            _ = service.stopped() => anyhow::bail!("Transport stopped"),
            _ = terminate.recv() => break,
            _ = interrupt.recv() => break,
            _ = tick.tick() => bridge.expire(),
            // If a broadcast lags, fail closed instead of risking lost decisions.
            message = messages.recv() => bridge.message(message?),
            peer = discoveries.recv() => bridge.endpoint(peer?),
            line = input.recv() => {
                let Some(line) = line else { break; };
                match serde_json::from_str(&line) {
                    Ok(Command::Quit) => break,
                    Ok(Command::Announce) => {
                        service.reannounce();
                        None
                    }
                    Ok(command) => bridge.command(command),
                    Err(_) => Some(json!({"type":"error","message":"无法识别快速分享指令。"})),
                }
            }
        };
        if let Some(event) = event {
            emit(event)?;
        }
    }
    bridge.command(Command::Quit);
    Ok(())
}

async fn run() -> Result<()> {
    let mut args = std::env::args_os().skip(1);
    let directory = PathBuf::from(
        args.next()
            .ok_or_else(|| anyhow::anyhow!("Missing directory"))?,
    );
    anyhow::ensure!(args.next().is_none() && directory.is_absolute());
    std::fs::create_dir_all(&directory)?;
    let mut service = RQS::new(Visibility::Visible, None, Some(directory.canonicalize()?));
    let result = serve(&mut service).await;
    service.stop().await;
    result
}

#[tokio::main]
async fn main() -> ExitCode {
    // No service logger or panic details on either stream. Only the JSONL
    // protocol may carry user content to the parent.
    std::panic::set_hook(Box::new(|_| {}));
    if run().await.is_err() {
        let _ = emit(
            json!({"type":"error","message":"快速分享服务不可用，请检查下载目录和本地网络后重试。"}),
        );
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
