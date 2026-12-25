mod gc;
mod landed;
mod symbolize;
mod workshop;

use std::process::ExitCode;

pub enum Stop {
    Failed,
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
        "gc" => gc::run(&args),
        "landed" => landed::run(&args),
        "symbolize" => symbolize::run(&args),
        _ => {
            println!("ERROR: dev: no tool is named {name:?} (gc, landed, symbolize)");
            return ExitCode::from(2);
        }
    };
    match done {
        Ok(()) => ExitCode::SUCCESS,
        Err(Stop::Failed) => ExitCode::from(1),
        Err(Stop::Because(why)) => {
            println!("ERROR: {name}: {why}");
            ExitCode::from(2)
        }
    }
}
