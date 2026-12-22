//! Socket operations trait — the interface the proc manager uses for
//! socket I/O without depending on a concrete `NetClient` implementation.
//!
//! The sidecar crate provides `NetClient<K, A>` which implements this
//! trait; procmgr stores `Box<dyn SocketOps>` to dispatch socket reads
//! and writes from applets.

/// SOL_SOCKET level for setsockopt/getsockopt.
pub const SOL_SOCKET: u32 = 1;
/// IPPROTO_TCP level.
pub const IPPROTO_TCP: u32 = 6;
/// SO_REUSEADDR: allow reuse of local addresses.
pub const SO_REUSEADDR: u32 = 2;
/// TCP_NODELAY: disable Nagle's algorithm.
pub const TCP_NODELAY: u32 = 1;
/// SO_KEEPALIVE: enable TCP keepalive.
pub const SO_KEEPALIVE: u32 = 9;

/// Socket operations that the proc manager dispatches for socket FDs.
/// Implemented by the sidecar's `NetClient<K, A>`.
pub trait SocketOps {
    /// Create a socket. Returns the driver-side socket ID.
    fn socket(&mut self, sock_type: u16) -> Result<u32, u16>;

    /// Connect to a remote address.
    fn connect(&mut self, id: u32, ip: u32, port: u16) -> Result<(), u16>;

    /// Send data on a connected socket. Returns bytes accepted.
    fn send(&mut self, id: u32, data: &[u8]) -> Result<usize, u16>;

    /// sendto on a stream socket. The destination is present only when the
    /// caller supplied a non-NULL sockaddr; Linux ignores it on a connected
    /// stream, while an unconnected stream still fails as a send would. The
    /// default preserves the old client behavior for simple test doubles.
    fn send_to(&mut self, id: u32, data: &[u8], dest: Option<(u32, u16)>) -> Result<usize, u16> {
        let _ = dest;
        self.send(id, data)
    }

    /// Receive data from a socket. Returns bytes read.
    fn recv(&mut self, id: u32, buf: &mut [u8]) -> Result<usize, u16>;

    /// Bind a socket to a local address.
    fn bind(&mut self, id: u32, ip: u32, port: u16) -> Result<(), u16>;

    /// Transition a bound socket to listening.
    fn listen(&mut self, id: u32) -> Result<(), u16>;

    /// Accept a pending connection. Returns a new socket ID.
    fn accept(&mut self, id: u32) -> Result<u32, u16>;

    /// Accept and return the new socket ID plus the peer's Host-order IPv4
    /// address and port. Implementations that do not know the peer keep the
    /// old accept behavior with a zero address; NetClient overrides this so
    /// accept(2) can fill its sockaddr_in instead of a zero trailer.
    fn accept_peer(&mut self, id: u32) -> Result<(u32, u32, u16), u16> {
        self.accept(id).map(|new_id| (new_id, 0, 0))
    }

    /// The peer address of a connected/accepted socket, if the client knows
    /// it. recvfrom uses this to report the source instead of zeroes.
    fn peer_addr(&self, id: u32) -> Option<(u32, u16)> {
        let _ = id;
        None
    }

    /// The local address a socket is bound to, if the client knows it.
    /// getsockname uses this to fill sockaddr_in instead of zeroes.
    fn local_addr(&self, id: u32) -> Option<(u32, u16)> {
        let _ = id;
        None
    }

    /// Close a socket on the driver side.
    fn close_socket(&mut self, id: u32) -> Result<(), u16>;

    /// Poll a socket for readability/writability (POLLIN=0x1, POLLOUT=0x4).
    /// A service may report only readability; the sidecar maps what it gets.
    fn poll(&mut self, id: u32) -> Result<u16, u16>;

    /// Shutdown part of a socket: 0=SHUT_RD, 1=SHUT_WR, 2=SHUT_RDWR.
    fn shutdown(&mut self, id: u32, how: u8) -> Result<(), u16>;

    /// Set a socket option. `level`=SOL_SOCKET(0) or IPPROTO_TCP(6),
    /// `optname` is the option code (e.g. SO_REUSEADDR=2, TCP_NODELAY=1).
    /// `optval` carries the option value (typically 4 bytes for int flags).
    /// Returns Ok(()) on success; the driver may ignore unknown options.
    fn setsockopt(&mut self, id: u32, level: u32, optname: u32, optval: &[u8]) -> Result<(), u16> {
        let _ = (id, level, optname, optval);
        Ok(())
    }

    /// Get a socket option. Returns the option value in `optval`.
    fn getsockopt(&mut self, id: u32, level: u32, optname: u32, optval: &mut [u8]) -> Result<usize, u16> {
        let _ = (id, level, optname);
        // Default: fill with zeros.
        for b in optval.iter_mut() { *b = 0; }
        Ok(optval.len())
    }
}
