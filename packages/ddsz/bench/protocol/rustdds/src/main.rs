//! RustDDS adapter for the checked UDP protocol comparison.
//!
//! It mirrors bench/protocol/ddsz.zig: the same frame shape
//! (`uint64 seq, uint64 sent_ns, sequence<octet> payload`), the same roles and
//! the same JSON accounting, so benchmark.py can drive RustDDS with the same
//! gates as the other engines. RustDDS serializes the frame with its serde CDR
//! adapter (CDR little-endian), which is its native typed path.

use std::env;
use std::io::Read;
use std::time::Duration;

use rustdds::{
    policy::{History, Reliability, ResourceLimits},
    DomainParticipantBuilder, QosPolicyBuilder, ReadCondition, TopicKind,
};
use serde::{Deserialize, Serialize};

const DATA_TOPIC: &str = "protocol/data";
const PING_TOPIC: &str = "protocol/ping";
const PONG_TOPIC: &str = "protocol/pong";
const TYPE_NAME: &str = "protocol::Frame";
const SOCKET_BUFFER: usize = 4 * 1024 * 1024;

#[derive(Serialize, Deserialize, Clone, Debug)]
struct Frame {
    seq: u64,
    sent_ns: u64,
    payload: Vec<u8>,
}

fn now_ns() -> u64 {
    let mut ts = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC, &mut ts) };
    (ts.tv_sec as u64) * 1_000_000_000 + ts.tv_nsec as u64
}

fn pattern(size: usize) -> Vec<u8> {
    (0..size)
        .map(|i| i.wrapping_mul(131).wrapping_add(17) as u8)
        .collect()
}

fn frame(seq: u64, sent_ns: u64, expected: &[u8]) -> Frame {
    Frame {
        seq,
        sent_ns,
        payload: expected.to_vec(),
    }
}

struct Args {
    role: String,
    domain: u16,
    count: u64,
    size: usize,
    reliable: bool,
    batched: bool,
    timeout_s: u64,
}

fn parse_args() -> Args {
    let mut it = env::args().skip(1);
    let role = it.next().expect("role");
    let domain: u16 = it.next().expect("domain").parse().expect("domain");
    let count: u64 = it.next().expect("count").parse().expect("count");
    let size: usize = it.next().expect("size").parse().expect("size");
    let reliable = it.next().expect("reliable") == "1";
    let batched = it.next().expect("batched") == "1";
    let timeout_s: u64 = it.next().expect("timeout").parse().expect("timeout");
    Args {
        role,
        domain,
        count,
        size,
        reliable,
        batched,
        timeout_s,
    }
}

fn qos(reliable: bool) -> rustdds::QosPolicies {
    QosPolicyBuilder::new()
        .reliability(if reliable {
            Reliability::Reliable {
                max_blocking_time: rustdds::Duration::from_secs(10),
            }
        } else {
            Reliability::BestEffort
        })
        .history(History::KeepAll)
        .resource_limits(ResourceLimits {
            max_samples: 32768,
            max_instances: 1,
            max_samples_per_instance: 32768,
        })
        .build()
}

fn participant(domain: u16) -> rustdds::DomainParticipant {
    DomainParticipantBuilder::new(domain)
        .socket_receive_buffer_size(SOCKET_BUFFER)
        .build()
        .expect("participant")
}

fn has_reader(participant: &rustdds::DomainParticipant, topic: &str) -> bool {
    participant
        .discovered_readers()
        .iter()
        .any(|r| r.subscription_topic_data.topic_name == topic)
}

fn wait_for_reader(participant: &rustdds::DomainParticipant, topic: &str, timeout_s: u64) {
    let deadline = now_ns() + timeout_s * 1_000_000_000;
    while !has_reader(participant, topic) {
        if now_ns() > deadline {
            eprintln!("match timeout");
            std::process::exit(2);
        }
        std::thread::sleep(Duration::from_millis(1));
    }
}

fn run_pub(args: &Args) {
    let participant = participant(args.domain);
    let qos = qos(args.reliable);
    let topic = participant
        .create_topic(
            DATA_TOPIC.to_string(),
            TYPE_NAME.to_string(),
            &qos,
            TopicKind::NoKey,
        )
        .expect("topic");
    let publisher = participant.create_publisher(&qos).expect("publisher");
    let writer = publisher
        .create_datawriter_no_key_cdr::<Frame>(&topic, Some(qos.clone()))
        .expect("writer");
    println!(
        "{{\"ready\":true,\"engine\":\"rustdds\",\"role\":\"pub\",\"reliable\":{}}}",
        args.reliable
    );
    wait_for_reader(&participant, DATA_TOPIC, args.timeout_s);

    let expected = pattern(args.size);
    let start = now_ns();
    let burst = if args.batched { 32 } else { 1 };
    let mut sent: u64 = 0;
    while sent < args.count {
        let n = burst.min(args.count - sent);
        for i in 0..n {
            let sample = frame(sent + i, start, &expected);
            writer.write(sample, None).expect("write");
        }
        sent += n;
    }
    let write_ns = now_ns() - start;
    if args.reliable {
        let _ = writer.wait_for_acknowledgments(Duration::from_secs(10));
    }
    let markers = if args.reliable { 1 } else { 10 };
    for _ in 0..markers {
        let sample = frame(u64::MAX, args.count, &expected);
        writer.write(sample, None).expect("write marker");
        std::thread::sleep(Duration::from_millis(10));
    }
    let acked = if args.reliable {
        writer
            .wait_for_acknowledgments(Duration::from_secs(10))
            .unwrap_or(false)
    } else {
        true
    };
    println!(
        "{{\"engine\":\"rustdds\",\"role\":\"pub\",\"written\":{},\"bytes\":{},\"write_ns\":{},\"acked\":{},\"errors\":0}}",
        args.count, args.size, write_ns, acked
    );
}

fn run_sub(args: &Args) {
    let participant = participant(args.domain);
    let qos = qos(args.reliable);
    let topic = participant
        .create_topic(
            DATA_TOPIC.to_string(),
            TYPE_NAME.to_string(),
            &qos,
            TopicKind::NoKey,
        )
        .expect("topic");
    let subscriber = participant.create_subscriber(&qos).expect("subscriber");
    let mut reader = subscriber
        .create_datareader_no_key_cdr::<Frame>(&topic, Some(qos.clone()))
        .expect("reader");
    println!(
        "{{\"ready\":true,\"engine\":\"rustdds\",\"role\":\"sub\",\"reliable\":{}}}",
        args.reliable
    );

    let expected = pattern(args.size);
    let mut seen = vec![0u64; ((args.count + 63) / 64) as usize];
    let mut received: u64 = 0;
    let mut duplicates: u64 = 0;
    let mut late: u64 = 0;
    let mut last_seq: u64 = 0;
    let mut start: u64 = 0;
    let mut last: u64 = 0;
    let mut ended: u64 = 0;
    let mut spins: u32 = 0;
    let deadline = now_ns() + args.timeout_s * 1_000_000_000;
    loop {
        match reader.take(1024, ReadCondition::not_read()) {
            Ok(samples) if !samples.is_empty() => {
                for sample in samples {
                    let value = sample.into_value();
                    if value.payload != expected {
                        eprintln!("bad payload");
                        std::process::exit(2);
                    }
                    if value.seq == u64::MAX {
                        if value.sent_ns != args.count {
                            eprintln!("bad end count");
                            std::process::exit(2);
                        }
                        if ended == 0 {
                            ended = now_ns();
                        }
                    } else {
                        if value.seq >= args.count || value.sent_ns == 0 {
                            eprintln!("bad sample identity");
                            std::process::exit(2);
                        }
                        let index = (value.seq / 64) as usize;
                        let mask = 1u64 << (value.seq % 64);
                        if seen[index] & mask != 0 {
                            duplicates += 1;
                        } else {
                            seen[index] |= mask;
                            received += 1;
                            if received > 1 && value.seq < last_seq {
                                late += 1;
                            }
                            last_seq = value.seq;
                            if start == 0 {
                                start = value.sent_ns;
                            } else if start != value.sent_ns {
                                eprintln!("start timestamp mismatch");
                                std::process::exit(2);
                            }
                            last = now_ns();
                        }
                    }
                }
            }
            Ok(_) => {
                spins = spins.wrapping_add(1);
                if spins & 15 == 0 {
                    let now = now_ns();
                    if (ended != 0 && now - ended > 500_000_000) || now > deadline {
                        break;
                    }
                }
                std::thread::sleep(Duration::from_micros(50));
            }
            Err(error) => {
                eprintln!("read error {error:?}");
                std::process::exit(2);
            }
        }
        if !args.reliable && received == args.count && ended != 0 {
            break;
        }
    }
    if start == 0 || ended == 0 || last <= start {
        eprintln!("incomplete measurement: received={received} end={ended}");
        std::process::exit(3);
    }
    println!(
        "{{\"engine\":\"rustdds\",\"role\":\"sub\",\"received\":{},\"lost\":{},\"duplicates\":{},\"late\":{},\"wrong\":0,\"elapsed_ns\":{},\"bytes\":{}}}",
        received,
        args.count - received,
        duplicates,
        late,
        last - start,
        args.size
    );
}

fn run_ping(args: &Args) {
    let participant = participant(args.domain);
    let qos = qos(args.reliable);
    let out_topic = participant
        .create_topic(
            PING_TOPIC.to_string(),
            TYPE_NAME.to_string(),
            &qos,
            TopicKind::NoKey,
        )
        .expect("ping topic");
    let in_topic = participant
        .create_topic(
            PONG_TOPIC.to_string(),
            TYPE_NAME.to_string(),
            &qos,
            TopicKind::NoKey,
        )
        .expect("pong topic");
    let publisher = participant.create_publisher(&qos).expect("publisher");
    let writer = publisher
        .create_datawriter_no_key_cdr::<Frame>(&out_topic, Some(qos.clone()))
        .expect("writer");
    let subscriber = participant.create_subscriber(&qos).expect("subscriber");
    let mut reader = subscriber
        .create_datareader_no_key_cdr::<Frame>(&in_topic, Some(qos.clone()))
        .expect("reader");
    println!(
        "{{\"ready\":true,\"engine\":\"rustdds\",\"role\":\"ping\",\"reliable\":{}}}",
        args.reliable
    );
    wait_for_reader(&participant, PING_TOPIC, args.timeout_s);

    let expected = pattern(args.size);
    let total = args.count + 500;
    let mut rtts: Vec<u64> = Vec::with_capacity(args.count as usize);
    for i in 0..total {
        let start = now_ns();
        let sample = frame(i, start, &expected);
        writer.write(sample, None).expect("write");
        let mut spins: u32 = 0;
        loop {
            match reader.take_next_sample() {
                Ok(Some(reply)) => {
                    let value = reply.into_value();
                    if value.seq != i || value.sent_ns != start || value.payload != expected {
                        eprintln!("stale reply");
                        std::process::exit(2);
                    }
                    break;
                }
                Ok(None) => {
                    spins = spins.wrapping_add(1);
                    if spins & 255 == 0 && now_ns() - start > args.timeout_s * 1_000_000_000 {
                        eprintln!("reply timeout");
                        std::process::exit(2);
                    }
                    std::hint::spin_loop();
                }
                Err(error) => {
                    eprintln!("read error {error:?}");
                    std::process::exit(2);
                }
            }
        }
        if i >= 500 {
            rtts.push(now_ns() - start);
        }
    }
    rtts.sort_unstable();
    let p50 = rtts[rtts.len() / 2];
    let p99 = rtts[rtts.len() * 99 / 100];
    println!(
        "{{\"engine\":\"rustdds\",\"role\":\"ping\",\"count\":{},\"bytes\":{},\"reliable\":{},\"p50_ns\":{},\"p99_ns\":{},\"wrong\":0}}",
        args.count, args.size, args.reliable, p50, p99
    );
}

fn run_pong(args: &Args) {
    let participant = participant(args.domain);
    let qos = qos(args.reliable);
    let out_topic = participant
        .create_topic(
            PONG_TOPIC.to_string(),
            TYPE_NAME.to_string(),
            &qos,
            TopicKind::NoKey,
        )
        .expect("pong topic");
    let in_topic = participant
        .create_topic(
            PING_TOPIC.to_string(),
            TYPE_NAME.to_string(),
            &qos,
            TopicKind::NoKey,
        )
        .expect("ping topic");
    let publisher = participant.create_publisher(&qos).expect("publisher");
    let writer = publisher
        .create_datawriter_no_key_cdr::<Frame>(&out_topic, Some(qos.clone()))
        .expect("writer");
    let subscriber = participant.create_subscriber(&qos).expect("subscriber");
    let mut reader = subscriber
        .create_datareader_no_key_cdr::<Frame>(&in_topic, Some(qos.clone()))
        .expect("reader");
    println!(
        "{{\"ready\":true,\"engine\":\"rustdds\",\"role\":\"pong\",\"reliable\":{}}}",
        args.reliable
    );

    let expected = pattern(args.size);
    let total = args.count + 500;
    let mut received: u64 = 0;
    let mut spins: u32 = 0;
    let deadline = now_ns() + args.timeout_s * 1_000_000_000;
    while received < total {
        // Latency workload: take one sample at a time and spin, so the reply is
        // not delayed by a poll sleep. Throughput roles use batched takes.
        match reader.take_next_sample() {
            Ok(Some(sample)) => {
                let value = sample.into_value();
                if value.seq != received || value.payload != expected {
                    eprintln!("pong sequence mismatch");
                    std::process::exit(2);
                }
                writer.write(value, None).expect("write");
                received += 1;
                spins = 0;
            }
            Ok(None) => {
                spins = spins.wrapping_add(1);
                if spins & 255 == 0 && now_ns() > deadline {
                    eprintln!("pong timeout");
                    std::process::exit(2);
                }
                std::hint::spin_loop();
            }
            Err(error) => {
                eprintln!("read error {error:?}");
                std::process::exit(2);
            }
        }
    }
    println!(
        "{{\"engine\":\"rustdds\",\"role\":\"pong\",\"received\":{},\"wrong\":0}}",
        received
    );
    if env::var_os("DDSZ_BENCH_HOLD_PONG").is_some() {
        let mut buffer = [0u8; 1];
        let _ = std::io::stdin().read(&mut buffer);
    }
}

fn main() {
    let args = parse_args();
    match args.role.as_str() {
        "pub" => run_pub(&args),
        "sub" => run_sub(&args),
        "ping" => run_ping(&args),
        "pong" => run_pong(&args),
        other => {
            eprintln!("unknown role {other}");
            std::process::exit(2);
        }
    }
}
