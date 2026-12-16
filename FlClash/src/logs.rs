// SPDX-License-Identifier: GPL-3.0-or-later
//! A thread-local subscriber for a single VM's current-thread Tokio runtime.
use crate::monitor::Monitor;
use concord_common::{CoreEvent, EventSink, LogLevel, LogRecord};
use std::sync::Arc;
use tracing::{Event, Level, Metadata, Subscriber, field, span, subscriber::Interest};

pub(crate) struct GuestLog(pub Arc<Monitor>);

fn level(value: &Level) -> LogLevel {
    match *value {
        Level::WARN => LogLevel::Warning,
        Level::ERROR => LogLevel::Error,
        Level::INFO => LogLevel::Info,
        _ => LogLevel::Debug,
    }
}

#[derive(Default)]
struct Message(String);

impl field::Visit for Message {
    fn record_debug(&mut self, field: &field::Field, value: &dyn std::fmt::Debug) {
        // Never copy structured fields such as HTTP headers or proxy settings.
        if field.name() == "message" {
            self.0 = format!("{value:?}");
        }
    }
}

impl Subscriber for GuestLog {
    fn register_callsite(&self, _: &'static Metadata<'static>) -> Interest {
        Interest::sometimes()
    }
    fn enabled(&self, metadata: &Metadata<'_>) -> bool {
        metadata.is_event() && self.0.accepts(level(metadata.level()))
    }
    fn event(&self, event: &Event<'_>) {
        let mut message = Message::default();
        event.record(&mut message);
        if !message.0.is_empty() {
            self.0.publish(CoreEvent::Log(LogRecord {
                level: level(event.metadata().level()),
                payload: message.0,
            }));
        }
    }
    fn new_span(&self, _: &span::Attributes<'_>) -> span::Id {
        span::Id::from_u64(1)
    }
    fn record(&self, _: &span::Id, _: &span::Record<'_>) {}
    fn record_follows_from(&self, _: &span::Id, _: &span::Id) {}
    fn enter(&self, _: &span::Id) {}
    fn exit(&self, _: &span::Id) {}
}

#[test]
fn log_filters_and_subscribers_do_not_cross_workers() {
    let a = Arc::new(Monitor::default());
    let b = Arc::new(Monitor::default());
    tracing::subscriber::with_default(GuestLog(a.clone()), || {
        tracing::warn!("first worker");
        tracing::subscriber::with_default(GuestLog(b.clone()), || {
            tracing::info!("second worker");
            tracing::error!("provider https://example.invalid/private");
        });
        tracing::debug!("ignored");
    });
    let first = a.log_text();
    let second = b.log_text();
    assert!(
        first.contains("first worker")
            && !first.contains("second worker")
            && !first.contains("ignored")
    );
    assert!(
        second.contains("second worker")
            && !second.contains("first worker")
            && !second.contains("private")
    );
}
