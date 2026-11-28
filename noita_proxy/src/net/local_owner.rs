//! Resolve the client side of the exact loopback connection against the
//! retained Noita handle. A process name or a PID alone cannot prove custody.

use std::net::TcpStream;

use crate::discord_presence::OwnedGame;

#[cfg(windows)]
pub(super) fn owns_stream(game: &OwnedGame, stream: &TcpStream) -> bool {
    if !game.is_alive() {
        return false;
    }
    let (Ok(std::net::SocketAddr::V4(client)), Ok(std::net::SocketAddr::V4(proxy))) =
        (stream.peer_addr(), stream.local_addr())
    else {
        return false;
    };
    client.ip().is_loopback()
        && proxy.ip().is_loopback()
        && windows::has_owner(client, proxy, game.pid)
        && game.is_alive()
}

#[cfg(not(windows))]
pub(super) fn owns_stream(_: &OwnedGame, _: &TcpStream) -> bool {
    false
}

#[cfg(windows)]
mod windows {
    use std::{ffi::c_void, mem::{offset_of, size_of}, net::SocketAddrV4, ptr, slice};

    const AF_INET: u32 = 2;
    const TCP_TABLE_OWNER_PID_CONNECTIONS: u32 = 4;
    const ESTABLISHED: u32 = 5;
    const ERROR_INSUFFICIENT_BUFFER: u32 = 122;
    const MAX_TABLE_BYTES: u32 = 16 * 1024 * 1024;

    #[repr(C)]
    struct TcpRow {
        state: u32,
        local_address: u32,
        local_port: u32,
        remote_address: u32,
        remote_port: u32,
        pid: u32,
    }

    #[repr(C)]
    struct TcpTable {
        count: u32,
        first_row: TcpRow,
    }

    #[link(name = "iphlpapi")]
    unsafe extern "system" {
        fn GetExtendedTcpTable(buffer: *mut c_void, bytes: *mut u32, sort: i32,
            family: u32, class: u32, reserved: u32) -> u32;
    }

    pub(super) fn has_owner(client: SocketAddrV4, proxy: SocketAddrV4, pid: u32) -> bool {
        let mut bytes = 0;
        let mut table = Vec::<u32>::new();
        for _ in 0..3 {
            let buffer = if table.is_empty() { ptr::null_mut() } else { table.as_mut_ptr().cast() };
            // The buffer is aligned for the DWORD fields and sized for the
            // supplied byte count. Windows may return a larger required size.
            match unsafe { GetExtendedTcpTable(buffer, &mut bytes, 0, AF_INET,
                TCP_TABLE_OWNER_PID_CONNECTIONS, 0) } {
                ERROR_INSUFFICIENT_BUFFER if (size_of::<u32>() as u32..=MAX_TABLE_BYTES).contains(&bytes) => {
                    table.resize((bytes as usize).div_ceil(size_of::<u32>()), 0);
                }
                0 => return table_has_owner(&table, bytes as usize, client, proxy, pid),
                _ => return false,
            }
        }
        false
    }

    fn table_has_owner(table: &[u32], bytes: usize, client: SocketAddrV4, proxy: SocketAddrV4, pid: u32) -> bool {
        let offset = offset_of!(TcpTable, first_row);
        if bytes < offset || bytes > size_of_val(table) {
            return false;
        }
        let count = table[0] as usize;
        if count > (bytes - offset) / size_of::<TcpRow>() {
            return false;
        }
        // TcpRow is a C layout of DWORD values, including any alignment
        // padding accounted for by offset_of and size_of above.
        let rows = unsafe { slice::from_raw_parts(table.as_ptr().cast::<u8>().add(offset).cast::<TcpRow>(), count) };
        rows.iter().any(|row| row.state == ESTABLISHED && row.pid == pid
            && row.local_address.to_ne_bytes() == client.ip().octets()
            && row.remote_address.to_ne_bytes() == proxy.ip().octets()
            && u16::from_be(row.local_port as u16) == client.port()
            && u16::from_be(row.remote_port as u16) == proxy.port())
    }

    #[cfg(test)]
    #[test]
    fn session_rules_windows_owner_matches_the_exact_client_tuple() {
        let listener = std::net::TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, 0)).unwrap();
        let client = std::net::TcpStream::connect(listener.local_addr().unwrap()).unwrap();
        let (proxy, remote) = listener.accept().unwrap();
        let (std::net::SocketAddr::V4(client), std::net::SocketAddr::V4(proxy)) =
            (remote, proxy.local_addr().unwrap())
        else { unreachable!() };
        let pid = std::process::id();
        assert!(has_owner(client, proxy, pid));
        assert!(!has_owner(client, proxy, 0));
        assert!(!has_owner(SocketAddrV4::new(*client.ip(), 0), proxy, pid));
    }
}
