// Cross-process checked ping-pong on iceoryx2, matching the ddsz checked
// adapter shape: role count payload timeout_s, full payload memcpy and
// validation on every hop, per-sample RTT percentiles.
use iceoryx2::prelude::*;
use iceoryx2::service::ipc;
use std::time::{Duration, Instant};

fn warmup_for(payload: usize) -> u64 {
    if payload >= 30 * 1024 * 1024 {
        5
    } else if payload >= 1024 * 1024 {
        50
    } else {
        500
    }
}
const PROBE_SEQ: u64 = u64::MAX;

fn pattern(len: usize) -> Vec<u8> {
    let mut v = vec![0u8; len];
    for i in 16..len {
        v[i] = 0xABu8 ^ ((i as u32 * 31) as u8);
    }
    v
}

/// Checked throughput: pub streams as fast as the subscriber allows (loan
/// retries provide backpressure), sub validates every payload and reports
/// the delivered rate and sequence gaps.
fn throughput(
    role: &str,
    seconds: u64,
    payload: usize,
    _timeout: Duration,
) -> Result<(), Box<dyn std::error::Error>> {
    let node = NodeBuilder::new()
        .name(&NodeName::new(if role == "pub" {
            "ddsz-iox2-tpub"
        } else {
            "ddsz-iox2-tsub"
        })?)
        .create::<ipc::Service>()?;
    let service = node
        .service_builder(&ServiceName::new("DdszBenchThroughput")?)
        .publish_subscribe::<[u8]>()
        .max_publishers(1)
        .max_subscribers(1)
        .history_size(0)
        .subscriber_max_buffer_size(8)
        .enable_safe_overflow(false)
        .open_or_create()?;
    let expected = pattern(payload);
    let run = Duration::from_secs(seconds);

    if role == "sub" {
        let subscriber = service.subscriber_builder().create()?;
        let start = Instant::now();
        let mut received = 0u64;
        let mut lost = 0u64;
        let mut wrong = 0u64;
        let mut last_seq: Option<u64> = None;
        while start.elapsed() < run {
            match subscriber.receive() {
                Ok(Some(sample)) => {
                    let bytes = sample.payload();
                    if bytes.len() != payload || bytes[16..] != expected[16..] {
                        wrong += 1;
                    }
                    let seq = u64::from_le_bytes(bytes[0..8].try_into().unwrap());
                    if let Some(prev) = last_seq {
                        if seq > prev + 1 {
                            lost += seq - prev - 1;
                        }
                    }
                    last_seq = Some(seq);
                    received += 1;
                }
                Ok(None) => std::hint::spin_loop(),
                Err(e) => {
                    eprintln!("receive error: {e}");
                    std::process::exit(6);
                }
            }
        }
        let elapsed = start.elapsed().as_secs_f64();
        println!(
            "{{\"engine\":\"iceoryx2\",\"role\":\"sub\",\"received\":{received},\"lost\":{lost},\"wrong\":{wrong},\"seconds\":{elapsed:.3},\"samples_per_s\":{:.0},\"mib_per_s\":{:.1}}}",
            received as f64 / elapsed,
            (received as f64 * payload as f64) / (1024.0 * 1024.0) / elapsed
        );
        return Ok(());
    }

    let publisher = service
        .publisher_builder()
        .initial_max_slice_len(payload)
        .create()?;
    let start = Instant::now();
    let mut sent = 0u64;
    let mut buf = expected.clone();
    'outer: while start.elapsed() < run {
        buf[0..8].copy_from_slice(&sent.to_le_bytes());
        loop {
            match unsafe { publisher.loan_slice_uninit(payload) } {
                Ok(uninit) => {
                    let mut sample = unsafe { uninit.assume_init() };
                    sample.payload_mut().copy_from_slice(&buf);
                    sample.send()?;
                    break;
                }
                Err(_) => {
                    if start.elapsed() >= run {
                        break 'outer;
                    }
                    std::hint::spin_loop();
                }
            }
        }
        sent += 1;
    }
    let elapsed = start.elapsed().as_secs_f64();
    println!(
        "{{\"engine\":\"iceoryx2\",\"role\":\"pub\",\"sent\":{sent},\"seconds\":{elapsed:.3},\"samples_per_s\":{:.0},\"mib_per_s\":{:.1}}}",
        sent as f64 / elapsed,
        (sent as f64 * payload as f64) / (1024.0 * 1024.0) / elapsed
    );
    Ok(())
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<String> = std::env::args().collect();
    if args.len() != 5 {
        eprintln!(
            "usage: {} <pong|ping|pub|sub> <count_or_seconds> <payload> <timeout_s>",
            args[0]
        );
        std::process::exit(2);
    }
    if args[1] == "pub" || args[1] == "sub" {
        let seconds: u64 = args[2].parse()?;
        let payload: usize = args[3].parse()?;
        let timeout = Duration::from_secs(args[4].parse()?);
        if payload < 16 || payload > 100 * 1024 * 1024 || seconds == 0 {
            eprintln!("invalid workload");
            std::process::exit(2);
        }
        return throughput(&args[1], seconds, payload, timeout);
    }
    let pong = args[1] == "pong";
    let count: u64 = args[2].parse()?;
    let payload: usize = args[3].parse()?;
    let timeout = Duration::from_secs(args[4].parse()?);
    if payload < 16 || payload > 100 * 1024 * 1024 || count == 0 {
        eprintln!("invalid workload");
        std::process::exit(2);
    }
    let warmup = warmup_for(payload);

    let node_name = if pong { "ddsz-iox2-pong" } else { "ddsz-iox2-ping" };
    eprintln!("step: node");
    let node = NodeBuilder::new()
        .name(&NodeName::new(node_name)?)
        .create::<ipc::Service>()?;
    eprintln!("step: services");
    let ping_service = node
        .service_builder(&ServiceName::new("DdszBenchPing")?)
        .publish_subscribe::<[u8]>()
        .max_publishers(1)
        .max_subscribers(1)
        .history_size(0)
        .subscriber_max_buffer_size(1)
        .enable_safe_overflow(true)
        .open_or_create()?;
    let pong_service = node
        .service_builder(&ServiceName::new("DdszBenchPong")?)
        .publish_subscribe::<[u8]>()
        .max_publishers(1)
        .max_subscribers(1)
        .history_size(0)
        .subscriber_max_buffer_size(1)
        .enable_safe_overflow(true)
        .open_or_create()?;

    eprintln!("step: matched");
    let expected = pattern(payload);
    let deadline = Instant::now() + timeout;

    if pong {
        eprintln!("step: pong ports");
        let subscriber = ping_service.subscriber_builder().create()?;
        let publisher = pong_service
            .publisher_builder()
            .initial_max_slice_len(payload)
            .create()?;
        eprintln!("step: pong loop");
        let mut received: u64 = 0;
        let mut spins: u32 = 0;
        while received < count + warmup {
            match subscriber.receive() {
                Ok(Some(sample)) => {
                    let bytes = sample.payload();
                    if bytes.len() != payload || bytes[16..] != expected[16..] {
                        eprintln!("payload mismatch");
                        std::process::exit(5);
                    }
                    let mut out = unsafe { publisher.loan_slice_uninit(payload)?.assume_init() };
                    out.payload_mut().copy_from_slice(bytes);
                    out.send()?;
                    let seq = u64::from_le_bytes(bytes[0..8].try_into().unwrap());
                    if seq != PROBE_SEQ {
                        received += 1;
                    }
                    spins = 0;
                }
                Ok(None) => {
                    spins += 1;
                    if spins & 0xFF == 0 && Instant::now() > deadline {
                        eprintln!("pong timeout at {received}");
                        std::process::exit(7);
                    }
                }
                Err(e) => {
                    eprintln!("receive error: {e}");
                    std::process::exit(6);
                }
            }
        }
        println!(
            "{{\"engine\":\"iceoryx2\",\"role\":\"pong\",\"received\":{received},\"wrong\":0}}"
        );
        return Ok(());
    }

    let publisher = ping_service
        .publisher_builder()
        .initial_max_slice_len(payload)
        .create()?;
    let subscriber = pong_service.subscriber_builder().create()?;
    let mut sent = expected.clone();

    // Matching phase: probes are echoed but not counted by the pong.
    loop {
        sent[0..8].copy_from_slice(&PROBE_SEQ.to_le_bytes());
        let mut out = unsafe { publisher.loan_slice_uninit(payload)?.assume_init() };
        out.payload_mut().copy_from_slice(&sent);
        out.send()?;
        let probe_deadline = Instant::now() + Duration::from_millis(10);
        let mut matched = false;
        while Instant::now() < probe_deadline {
            if let Ok(Some(sample)) = subscriber.receive() {
                if sample.payload() == &sent[..] {
                    matched = true;
                    break;
                }
            }
        }
        if matched {
            break;
        }
        if Instant::now() > deadline {
            eprintln!("match timeout");
            std::process::exit(4);
        }
    }

    let mut rtts: Vec<u64> = Vec::with_capacity(count as usize);
    for i in 0..(count + warmup) {
        let t0 = Instant::now();
        sent[0..8].copy_from_slice(&i.to_le_bytes());
        let mut out = unsafe { publisher.loan_slice_uninit(payload)?.assume_init() };
        out.payload_mut().copy_from_slice(&sent);
        out.send()?;
        let mut spins: u32 = 0;
        loop {
            match subscriber.receive() {
                Ok(Some(sample)) => {
                    let seq = u64::from_le_bytes(sample.payload()[0..8].try_into().unwrap());
                    if seq == PROBE_SEQ {
                        continue;
                    }
                    if sample.payload() != &sent[..] {
                        eprintln!("payload mismatch");
                        std::process::exit(5);
                    }
                    break;
                }
                Ok(None) => {
                    spins += 1;
                    if spins & 0xFF == 0 && Instant::now() > deadline {
                        eprintln!("reply timeout");
                        std::process::exit(7);
                    }
                }
                Err(e) => {
                    eprintln!("receive error: {e}");
                    std::process::exit(6);
                }
            }
        }
        if i >= warmup {
            rtts.push(t0.elapsed().as_nanos() as u64);
        }
    }
    rtts.sort_unstable();
    println!(
        "{{\"engine\":\"iceoryx2\",\"role\":\"ping\",\"count\":{},\"bytes\":{},\"p50_ns\":{},\"p99_ns\":{},\"wrong\":0}}",
        rtts.len(),
        payload,
        rtts[rtts.len() / 2],
        rtts[(rtts.len() * 99) / 100]
    );
    Ok(())
}
