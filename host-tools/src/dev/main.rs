mod boot;
mod builds;
mod check_target_purity;
mod ci;
mod elf;
mod fuzz;
mod gc;
mod golden;
mod guest_boot;
mod guest_choice;
mod guest_judge;
mod guest_kept;
mod guests;
mod init;
mod machine;
mod monitor;
mod patched_crates;
mod prebuilt;
mod profile;
mod qemu;
mod repro;
mod runs;
mod sdk;
mod shell;
mod size;
mod soak;
mod symbolize;
mod workshop;

use std::process::ExitCode;

fn main() -> ExitCode {
    let mut args = std::env::args().skip(1);
    let name = args.next().unwrap_or_default();
    let args: Vec<String> = args.collect();
    let done = Some(match name.as_str() {
        "boot" => boot::boot(&args),
        "check-target-purity" => check_target_purity::run(&args),
        "ci" => ci::run(&args),
        "fuzz" => fuzz::run(&args),
        "gc" => gc::run(&args),
        "golden" => golden::run(&args),
        "guest-boot" => guests::boot(&args),
        "guest-pieces" => guests::pieces(&args),
        "guests" => guests::run(&args),
        "init" => init::run(&args),
        "patched-crates" => patched_crates::run(&args),
        "profile" => profile::profile(&args),
        "prebuilt" => prebuilt::run(&args),
        "qemu" => qemu::run(&args),
        "repro" => repro::run(&args),
        "sdk" => sdk::run(&args),
        "size" => size::run(&args),
        "soak" => soak::run(&args),
        "symbolize" => symbolize::run(&args),
        _ => return devtools::finish(&name, devtools::run(&name, &args)),
    });
    devtools::finish(&name, done)
}
