use iceoryx2::prelude::*;
use std::time::Instant;

fn main() -> Result<(), Box<dyn core::error::Error>> {
    let n: usize = std::env::args().nth(1).and_then(|v| v.parse().ok()).unwrap_or(50);
    let node = NodeBuilder::new().create::<iceoryx2::service::ipc::Service>()?;

    let mut services = Vec::new();
    let start = Instant::now();
    for i in 0..n {
        let name = ServiceName::new(&format!("create/bench/{i}"))?;
        let service = node
            .service_builder(&name)
            .publish_subscribe::<[u8]>()
            .max_publishers(1)
            .max_subscribers(1)
            .history_size(0)
            .subscriber_max_buffer_size(1)
            .enable_safe_overflow(true)
            .create()?;
        services.push(service);
    }
    let create_elapsed = start.elapsed();
    println!(
        "iceoryx2 create service only: {:.0} ns/op ({} services, total {:.1} ms)",
        create_elapsed.as_nanos() as f64 / n as f64,
        n,
        create_elapsed.as_secs_f64() * 1e3
    );

    // Port churn on an existing service.
    let service = &services[0];
    let start = Instant::now();
    for _ in 0..n {
        let publisher = service.publisher_builder().create()?;
        let subscriber = service.subscriber_builder().create()?;
        drop(subscriber);
        drop(publisher);
    }
    let port_elapsed = start.elapsed();
    println!(
        "iceoryx2 port create+drop: {:.0} ns/op ({} ops)",
        port_elapsed.as_nanos() as f64 / n as f64,
        n
    );

    // Open the existing service and churn ports.
    let name = ServiceName::new("create/bench/0")?;
    let start = Instant::now();
    for _ in 0..n {
        let opened = node
            .service_builder(&name)
            .publish_subscribe::<[u8]>()
            .open()?;
        let publisher = opened.publisher_builder().create()?;
        let subscriber = opened.subscriber_builder().create()?;
        drop(subscriber);
        drop(publisher);
        drop(opened);
    }
    let open_elapsed = start.elapsed();
    println!(
        "iceoryx2 open service+ports+drop: {:.0} ns/op ({} ops)",
        open_elapsed.as_nanos() as f64 / n as f64,
        n
    );

    let start = Instant::now();
    drop(services);
    println!("iceoryx2 drop all services: {:.1} ms", start.elapsed().as_secs_f64() * 1e3);
    Ok(())
}
