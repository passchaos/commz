//! Cross-process ping-pong and throughput benchmark for iceoryx2.
//!
//! The parent process creates two publish-subscribe services and spawns the
//! child with `--role child`. Both use zero-copy loans and spin on receive,
//! mirroring iceoryx2's own publish-subscribe benchmark but across a real
//! process boundary.

use core::mem::MaybeUninit;
use iceoryx2::port::SendError;
use iceoryx2::prelude::*;
use std::io::{BufRead, BufReader};
use std::process::{Command, Stdio};
use std::time::Instant;

#[derive(Clone, Copy, PartialEq)]
enum Mode {
    PingPong,
    Throughput,
}

fn pin(cpu: usize) {
    unsafe {
        let mut set: libc::cpu_set_t = core::mem::zeroed();
        libc::CPU_ZERO(&mut set);
        libc::CPU_SET(cpu, &mut set);
        libc::sched_setaffinity(0, core::mem::size_of::<libc::cpu_set_t>(), &set);
    }
}

fn parse_arg(args: &[String], name: &str, default: &str) -> String {
    let mut i = 0;
    while i < args.len() {
        if args[i] == name && i + 1 < args.len() {
            return args[i + 1].clone();
        }
        i += 1;
    }
    default.to_string()
}

fn run_child(payload: usize, iterations: usize, cpu: usize, prefix: &str, mode: Mode) -> Result<(), Box<dyn core::error::Error>> {
    let node = NodeBuilder::new().create::<iceoryx2::service::ipc::Service>()?;
    let a2b = node.service_builder(&ServiceName::new(&format!("{prefix}/a2b"))?).publish_subscribe::<[u8]>().open()?;
    let b2a = node.service_builder(&ServiceName::new(&format!("{prefix}/b2a"))?).publish_subscribe::<[u8]>().open()?;
    let mut receiver = a2b.subscriber_builder().create()?;
    let sender = b2a.publisher_builder().initial_max_slice_len(payload).create()?;
    pin(cpu);

    match mode {
        Mode::PingPong => {
            println!("ready");
            for _ in 0..iterations {
                let sample = loop {
                    if let Some(sample) = receiver.receive()? {
                        break sample;
                    }
                    core::hint::spin_loop();
                };
                let len = sample.payload().len();
                drop(sample);
                let reply = unsafe { sender.loan_slice_uninit(len)?.assume_init() };
                reply.send()?;
            }
        }
        Mode::Throughput => {
            println!("ready");
            let mut count: usize = 0;
            while count < iterations {
                if let Some(sample) = receiver.receive()? {
                    count += 1;
                    drop(sample);
                } else {
                    core::hint::spin_loop();
                }
            }
            println!("child count={count}");
        }
    }
    Ok(())
}

fn run_parent(payload: usize, iterations: usize, cpu: usize, prefix: &str, mode: Mode) -> Result<(), Box<dyn core::error::Error>> {
    let node = NodeBuilder::new().create::<iceoryx2::service::ipc::Service>()?;
    let a2b_name = ServiceName::new(&format!("{prefix}/a2b"))?;
    let b2a_name = ServiceName::new(&format!("{prefix}/b2a"))?;
    let (buffer_size, safe_overflow) = match mode {
        Mode::PingPong => (1usize, true),
        Mode::Throughput => (1024usize, false),
    };
    let a2b = node
        .service_builder(&a2b_name)
        .publish_subscribe::<[u8]>()
        .max_publishers(1)
        .max_subscribers(1)
        .history_size(0)
        .subscriber_max_buffer_size(buffer_size)
        .enable_safe_overflow(safe_overflow)
        .create()?;
    let b2a = node
        .service_builder(&b2a_name)
        .publish_subscribe::<[u8]>()
        .max_publishers(1)
        .max_subscribers(1)
        .history_size(0)
        .subscriber_max_buffer_size(buffer_size)
        .enable_safe_overflow(safe_overflow)
        .create()?;

    let exe = std::env::current_exe()?;
    let mut child = Command::new(exe)
        .arg("--role").arg("child")
        .arg("--payload").arg(payload.to_string())
        .arg("--iterations").arg(iterations.to_string())
        .arg("--cpu").arg((cpu + 2).to_string())
        .arg("--prefix").arg(prefix)
        .arg("--mode").arg(if mode == Mode::PingPong { "pingpong" } else { "throughput" })
        .stdout(Stdio::piped())
        .spawn()?;

    let stdout = child.stdout.take().expect("child stdout");
    let mut reader = BufReader::new(stdout);
    let mut line = String::new();
    reader.read_line(&mut line)?;
    if line.trim() != "ready" {
        let _ = child.kill();
        return Err(format!("child did not become ready: {line}").into());
    }

    let sender = a2b.publisher_builder().initial_max_slice_len(payload).create()?;
    let receiver = b2a.subscriber_builder().create()?;
    pin(cpu);

    match mode {
        Mode::PingPong => {
            let mut receiver = receiver;
            let start = Instant::now();
            for _ in 0..iterations {
                let sample = unsafe { sender.loan_slice_uninit(payload)?.assume_init() };
                sample.send()?;
                loop {
                    if let Some(reply) = receiver.receive()? {
                        drop(reply);
                        break;
                    }
                    core::hint::spin_loop();
                }
            }
            let avg = (start.elapsed().as_nanos() / iterations as u128) as u64;
            println!(
                "iceoryx2-proc ipc pingpong payload={payload} iterations={iterations} avg_rt={avg}ns oneway_avg={}ns",
                avg / 2
            );
        }
        Mode::Throughput => {
            let start = Instant::now();
            let mut sent: usize = 0;
            while sent < iterations {
                let sample = unsafe { sender.loan_slice_uninit(payload)?.assume_init() };
                match sample.send() {
                    Ok(_) => sent += 1,
                    Err(SendError::UnableToDeliver) => core::hint::spin_loop(),
                    Err(e) => return Err(format!("send failed: {e:?}").into()),
                }
            }
            let elapsed = start.elapsed().as_secs_f64();
            println!(
                "iceoryx2-proc ipc throughput payload={payload} sent={sent} seconds={elapsed:.6} msgs_per_sec={:.0}",
                sent as f64 / elapsed
            );
        }
    }

    let _ = reader.read_line(&mut line);
    let status = child.wait()?;
    if !status.success() {
        return Err(format!("child failed: {status}").into());
    }
    Ok(())
}

fn main() -> Result<(), Box<dyn core::error::Error>> {
    let args: Vec<String> = std::env::args().collect();
    let role = parse_arg(&args, "--role", "parent");
    let payload: usize = parse_arg(&args, "--payload", "64").parse()?;
    let iterations: usize = parse_arg(&args, "--iterations", "1000000").parse()?;
    let cpu: usize = parse_arg(&args, "--cpu", "2").parse()?;
    let prefix = parse_arg(&args, "--prefix", "proc-bench");
    let mode = match parse_arg(&args, "--mode", "pingpong").as_str() {
        "throughput" => Mode::Throughput,
        _ => Mode::PingPong,
    };

    if role == "child" {
        run_child(payload, iterations, cpu, &prefix, mode)
    } else {
        run_parent(payload, iterations, cpu, &prefix, mode)
    }
}
