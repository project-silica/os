mod boot;
mod builds;
mod cargo;
mod check_deps;
mod check_docs;
mod check_protocols;
mod check_target_purity;
mod ci;
mod elf;
mod files;
mod fuzz;
mod gc;
mod git;
mod golden;
mod init;
mod json;
mod landed;
mod machine;
mod monitor;
mod patched_crates;
mod pin;
mod pins;
mod prebuilt;
mod profile;
mod qemu;
mod repro;
mod runs;
mod sdk;
mod sha256;
mod shell;
mod size;
mod soak;
mod symbolize;
mod sync;
mod workshop;

use std::process::ExitCode;

pub enum Stop {
    Failed,
    Told(u8),
    Because(String),
}

impl From<String> for Stop {
    fn from(why: String) -> Stop {
        Stop::Because(why)
    }
}

pub type Done = Result<(), Stop>;

pub fn stop<T>(why: impl Into<String>) -> Result<T, Stop> {
    Err(Stop::Because(why.into()))
}

fn main() -> ExitCode {
    let mut args = std::env::args().skip(1);
    let name = args.next().unwrap_or_default();
    let args: Vec<String> = args.collect();
    let done = match name.as_str() {
        "boot" => boot::boot(&args),
        "check-deps" => check_deps::run(&args),
        "check-docs" => check_docs::run(&args),
        "check-protocols" => check_protocols::run(&args),
        "check-target-purity" => check_target_purity::run(&args),
        "ci" => ci::run(&args),
        "fuzz" => fuzz::run(&args),
        "gc" => gc::run(&args),
        "golden" => golden::run(&args),
        "init" => init::run(&args),
        "landed" => landed::run(&args),
        "patched-crates" => patched_crates::run(&args),
        "profile" => profile::profile(&args),
        "pin" => pin::run(&args),
        "prebuilt" => prebuilt::run(&args),
        "qemu" => qemu::run(&args),
        "repro" => repro::run(&args),
        "sdk" => sdk::run(&args),
        "size" => size::run(&args),
        "soak" => soak::run(&args),
        "symbolize" => symbolize::run(&args),
        "sync" => sync::run(&args),
        _ => {
            println!("ERROR: dev: no tool is named {name:?}");
            return ExitCode::from(2);
        }
    };
    match done {
        Ok(()) => ExitCode::SUCCESS,
        Err(Stop::Failed) => ExitCode::from(1),
        Err(Stop::Told(code)) => ExitCode::from(code),
        Err(Stop::Because(why)) => {
            println!("ERROR: {name}: {why}");
            ExitCode::from(2)
        }
    }
}
