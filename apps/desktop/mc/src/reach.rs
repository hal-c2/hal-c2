//! How far a request got towards an HTTPS origin before it failed, which
//! ureq's error alone does not say: a timeout reads the same whether nothing
//! took the connection or something took it and fell silent, and a hang-up
//! the same before the first byte and in the middle of a TLS handshake.
//!
//! [`Reach`] sits between ureq's socket and its TLS, and watches.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use ureq::Agent;
use ureq::unversioned::resolver::DefaultResolver;
use ureq::unversioned::transport::{
    Buffers, ConnectProxyConnector, ConnectionDetails, Connector, NextTimeout, RustlsConnector,
    TcpConnector, Transport,
};

/// The types a TLS record starts with (RFC 8446 5.1, and TLS 1.2's
/// heartbeat).
const TLS_RECORDS: std::ops::RangeInclusive<u8> = 20..=24;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Got {
    /// No connection to the origin was made.
    Nowhere,
    /// One was, and the origin sent nothing on it.
    Connected,
    /// The first thing the origin sent was not TLS.
    NotTls,
    /// It was a TLS record.
    Tls,
}

/// How far the requests of one agent got. What the origin first sent stands,
/// whatever later connections come to.
#[derive(Clone, Debug)]
pub(crate) struct Reach {
    /// The origin's host and port. A connection to anywhere else is to the
    /// proxy on the way there, or where the origin sent the client on to.
    authority: Arc<str>,
    got: Arc<Mutex<Got>>,
}

impl Reach {
    pub fn new(origin: &str) -> Self {
        let authority = origin.split_once("://").map_or(origin, |(_, rest)| rest);
        Self {
            authority: authority.into(),
            got: Arc::new(Mutex::new(Got::Nowhere)),
        }
    }

    pub fn got(&self) -> Got {
        *self.got.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// ureq's own chain of connectors, with this one watching. `direct`
    /// leaves the environment's proxy out, as [`crate::http::config`] does.
    pub fn agent(&self, timeout: Duration, direct: bool) -> Agent {
        Agent::with_parts(
            crate::http::config(Some(timeout), direct),
            ().chain(ConnectProxyConnector::default())
                .chain(TcpConnector::default())
                .chain(self.clone())
                .chain(RustlsConnector::default()),
            DefaultResolver::default(),
        )
    }

    fn advance(&self, from: Got, to: Got) {
        let mut got = self.got.lock().unwrap_or_else(|e| e.into_inner());
        if *got == from {
            *got = to;
        }
    }
}

impl<In: Transport> Connector<In> for Reach {
    type Out = Watched<In>;

    fn connect(
        &self,
        details: &ConnectionDetails,
        chained: Option<In>,
    ) -> Result<Option<Self::Out>, ureq::Error> {
        let authority = details.uri.authority().map(|a| a.as_str());
        if chained.is_some() && authority == Some(&*self.authority) {
            self.advance(Got::Nowhere, Got::Connected);
        }
        Ok(chained.map(|transport| Watched {
            transport,
            reach: self.clone(),
        }))
    }
}

#[derive(Debug)]
pub(crate) struct Watched<In> {
    transport: In,
    reach: Reach,
}

impl<In: Transport> Transport for Watched<In> {
    fn buffers(&mut self) -> &mut dyn Buffers {
        self.transport.buffers()
    }

    fn transmit_output(&mut self, amount: usize, timeout: NextTimeout) -> Result<(), ureq::Error> {
        self.transport.transmit_output(amount, timeout)
    }

    fn await_input(&mut self, timeout: NextTimeout) -> Result<bool, ureq::Error> {
        let more = self.transport.await_input(timeout)?;
        if more {
            // What a proxy says before the origin is connected is not the
            // origin's: nothing advances from `Nowhere` here.
            let answered = match self.transport.buffers().input().first() {
                Some(record) if TLS_RECORDS.contains(record) => Got::Tls,
                _ => Got::NotTls,
            };
            self.reach.advance(Got::Connected, answered);
        }
        Ok(more)
    }

    fn is_open(&mut self) -> bool {
        self.transport.is_open()
    }

    fn is_tls(&self) -> bool {
        self.transport.is_tls()
    }
}
