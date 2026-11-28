//! Create the private Windows game with the child-process restriction in place.
//! A restart that stays in Noita can reuse its validated private process.
use std::{
    ffi::OsStr,
    io,
    mem::{size_of, zeroed},
    os::windows::{
        ffi::OsStrExt,
        io::{AsHandle, AsRawHandle, FromRawHandle, OwnedHandle},
    },
    path::Path,
    ptr::null_mut,
};

use winapi::{
    shared::minwindef::{FALSE, TRUE},
    um::{
        processthreadsapi::{
            CreateProcessW, DeleteProcThreadAttributeList, GetProcessMitigationPolicy,
            InitializeProcThreadAttributeList, LPPROC_THREAD_ATTRIBUTE_LIST, PROCESS_INFORMATION,
            TerminateProcess, UpdateProcThreadAttribute,
        },
        stringapiset::CompareStringOrdinal,
        winbase::{
            CREATE_UNICODE_ENVIRONMENT, EXTENDED_STARTUPINFO_PRESENT, STARTUPINFOEXW,
        },
        winnt::{PROCESS_MITIGATION_CHILD_PROCESS_POLICY, PROCESS_MITIGATION_POLICY},
    },
};

use crate::discord_presence::OwnedGame;

// Windows SDK values, also available in the newer Windows bindings.
const PROC_THREAD_ATTRIBUTE_CHILD_PROCESS_POLICY: usize = 0x0002_000E;
const PROCESS_CREATION_CHILD_PROCESS_RESTRICTED: u32 = 1;
const PROCESS_CHILD_PROCESS_POLICY: PROCESS_MITIGATION_POLICY = 13;
const PRIVATE_SAVE_ARGUMENT: &str = "-always_store_userdata_in_workdir";

struct ProcessAttributes(Vec<usize>);

impl ProcessAttributes {
    fn new() -> io::Result<Self> {
        let mut bytes = 0;
        // The first call obtains the buffer size. Windows reports that it is too small.
        unsafe { InitializeProcThreadAttributeList(null_mut(), 1, 0, &mut bytes) };
        if bytes == 0 {
            return Err(io::Error::last_os_error());
        }
        let mut storage = vec![0; bytes.div_ceil(size_of::<usize>())];
        if unsafe { InitializeProcThreadAttributeList(storage.as_mut_ptr().cast(), 1, 0, &mut bytes) }
            == FALSE
        {
            return Err(io::Error::last_os_error());
        }
        Ok(Self(storage))
    }

    fn as_ptr(&mut self) -> LPPROC_THREAD_ATTRIBUTE_LIST {
        self.0.as_mut_ptr().cast()
    }
}

impl Drop for ProcessAttributes {
    fn drop(&mut self) {
        // A ProcessAttributes owns an initialized list and its aligned storage.
        unsafe { DeleteProcThreadAttributeList(self.as_ptr()) };
    }
}

fn environment(overrides: &[(&str, &OsStr)]) -> Vec<u16> {
    let mut entries: Vec<(Vec<u16>, Vec<u16>)> = std::env::vars_os()
        .filter(|(name, _)| !overrides.iter().any(|(key, _)| name.eq_ignore_ascii_case(OsStr::new(key))))
        .map(|(name, value)| (name.encode_wide().collect(), value.encode_wide().collect()))
        .collect();
    entries.extend(overrides.iter().map(|(key, value)| {
        (key.encode_utf16().collect(), value.encode_wide().collect())
    }));
    // CreateProcessW expects ordinal, case-insensitive sorting by name.
    entries.sort_by(|(left, _), (right, _)| unsafe {
        CompareStringOrdinal(
            left.as_ptr(), left.len() as i32, right.as_ptr(), right.len() as i32, TRUE,
        )
    }.cmp(&2));
    let mut block = Vec::new();
    for (name, value) in entries {
        block.extend(name);
        block.push(b'=' as u16);
        block.extend(value);
        block.push(0);
    }
    block.push(0);
    block
}

fn create(
    executable: &Path,
    directory: &Path,
    arguments: &str,
    overrides: &[(&str, &OsStr)],
) -> io::Result<OwnedGame> {
    let executable: Vec<_> = executable.as_os_str().encode_wide().chain(Some(0)).collect();
    let directory: Vec<_> = directory.as_os_str().encode_wide().chain(Some(0)).collect();
    // The absolute Windows executable path cannot contain a quote. The argument
    // suffix is compiled in and contains no player-controlled text.
    let mut command_line = vec![b'"' as u16];
    command_line.extend(&executable[..executable.len() - 1]);
    command_line.extend("\" ".encode_utf16());
    command_line.extend(arguments.encode_utf16());
    command_line.push(0);
    let mut environment = environment(overrides);

    // Windows reads the referenced DWORD until the attribute list is destroyed.
    let mut child_policy = PROCESS_CREATION_CHILD_PROCESS_RESTRICTED;
    let mut attributes = ProcessAttributes::new()?;
    let updated = unsafe {
        UpdateProcThreadAttribute(
            attributes.as_ptr(), 0, PROC_THREAD_ATTRIBUTE_CHILD_PROCESS_POLICY,
            (&mut child_policy as *mut u32).cast(), size_of::<u32>(), null_mut(), null_mut(),
        )
    };
    if updated == FALSE {
        return Err(io::Error::last_os_error());
    }

    let mut startup: STARTUPINFOEXW = unsafe { zeroed() };
    startup.StartupInfo.cb = size_of::<STARTUPINFOEXW>() as u32;
    startup.lpAttributeList = attributes.as_ptr();
    let mut result: PROCESS_INFORMATION = unsafe { zeroed() };
    let started = unsafe {
        CreateProcessW(
            executable.as_ptr(), command_line.as_mut_ptr(), null_mut(), null_mut(), FALSE,
            EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT,
            environment.as_mut_ptr().cast(), directory.as_ptr(), &mut startup.StartupInfo, &mut result,
        )
    };
    if started == FALSE {
        return Err(io::Error::last_os_error());
    }
    // The handles are returned by our launch and closed exactly once.
    let process = unsafe { OwnedHandle::from_raw_handle(result.hProcess.cast()) };
    let _thread = unsafe { OwnedHandle::from_raw_handle(result.hThread.cast()) };
    // Windows applies the creation attribute before the process starts. Confirm
    // it from the returned handle without delaying the engine's module loading.
    let launched = (|| {
        let mut applied: PROCESS_MITIGATION_CHILD_PROCESS_POLICY = unsafe { zeroed() };
        let verified = unsafe {
            GetProcessMitigationPolicy(
                process.as_raw_handle().cast(), PROCESS_CHILD_PROCESS_POLICY,
                (&mut applied as *mut PROCESS_MITIGATION_CHILD_PROCESS_POLICY).cast(),
                size_of::<PROCESS_MITIGATION_CHILD_PROCESS_POLICY>(),
            )
        };
        if verified == FALSE {
            return Err(io::Error::last_os_error());
        }
        if applied.NoChildProcessCreation() == 0 {
            return Err(io::Error::new(io::ErrorKind::PermissionDenied,
                "Windows did not apply the private game's child-process restriction"));
        }
        OwnedGame::from_process_handle(process.as_handle(), result.dwProcessId)
    })();
    if launched.is_err() {
        // Close only the just-created private process if verification fails.
        // Leave its proxy available to retry.
        unsafe { TerminateProcess(process.as_raw_handle().cast(), 1) };
    }
    launched
}

pub(super) fn start(executable: &Path, directory: &Path, address: &str) -> io::Result<OwnedGame> {
    create(executable, directory, PRIVATE_SAVE_ARGUMENT, &[
        ("NP_NOITA_ADDR", OsStr::new(address)),
        ("SteamAppId", OsStr::new("881100")),
        ("SteamGameId", OsStr::new("881100")),
    ])
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, process::{Command, Stdio}, time::{Duration, Instant, SystemTime, UNIX_EPOCH}};

    const MARKER: &str = "COOPPLUS_PRIVATE_NOITA_TEST_MARKER";
    const FIXTURE_ARGS: &str = concat!(
        "--exact bookkeeping::noita_launcher::private_noita::tests::child_creation_fixture ",
        "--ignored --nocapture",
    );

    #[test]
    #[ignore = "Runs only as a child launched by the private process policy test"]
    fn child_creation_fixture() {
        let marker = std::env::var_os(MARKER).expect("owned fixture marker");
        let result = Command::new(std::env::current_exe().unwrap())
            .arg("--list").stdout(Stdio::null()).status();
        let code = result.map_or_else(|error| error.raw_os_error().unwrap_or(-1), |_| 0);
        fs::write(marker, code.to_string()).unwrap();
    }

    #[test]
    fn private_noita_policy_denies_child_creation_at_the_os_boundary() {
        let executable = std::env::current_exe().unwrap();
        let root = std::env::temp_dir();
        let cookie = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let marker = root.join(format!("coopplus-private-noita-{}-{cookie}.txt", std::process::id()));
        assert!(!marker.exists());
        let control = Command::new(&executable)
            .args(FIXTURE_ARGS.split_ascii_whitespace()).current_dir(&root)
            .env(MARKER, &marker).stdout(Stdio::null()).status().unwrap();
        assert!(control.success());
        assert_eq!(fs::read_to_string(&marker).unwrap(), "0");
        fs::remove_file(&marker).unwrap();

        let game = create(&executable, &root, FIXTURE_ARGS, &[(MARKER, marker.as_os_str())]).unwrap();
        let until = Instant::now() + Duration::from_secs(8);
        while game.is_alive() && Instant::now() < until {
            std::thread::sleep(Duration::from_millis(10));
        }
        assert!(!game.is_alive());
        let code: i32 = fs::read_to_string(&marker).unwrap().parse().unwrap();
        fs::remove_file(&marker).unwrap();
        assert!(matches!(code, 5 | 367), "child creation unexpectedly returned {code}");
    }
}
