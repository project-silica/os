use devtools::guests::{Boot, Ends, INIT, Say, Tests};
use devtools::lines::{Held, Line};
use std::collections::BTreeMap;

pub const REFUSED: &str = "guest exit code 17 via debug-exit";
pub const STOPPED: i32 = 143;
pub const LATE: i32 = 124;
const UP: &str = "BOOT OK";
pub const STARTED: &str = "kernel: boot: ";
const SHUT: &str = "init: shutting down";
pub const MONITOR: &str = "monitor: ";
pub const TROUBLE: [(&str, &str); 11] = [
    ("AUDIT: ", "init crash service="),
    ("init: ", " did not end in order"),
    ("init: ", " did not end within "),
    ("init: ", "cannot ask "),
    ("init: ", " ended asking to be started again"),
    ("devmgr: ", " started again"),
    ("devmgr: ", " did not end in order"),
    ("devmgr: ", " did not end within "),
    ("devmgr: ", "cannot ask "),
    ("volumes: ", "'s process faulted"),
    ("kernel: device ", " was refused "),
];

#[derive(Default)]
pub struct Heard {
    pub code: i32,
    pub told: String,
    pub serial: Vec<String>,
    pub beside: Vec<String>,
}

pub fn misplaced(boot: &Boot) -> Option<String> {
    let declared = |line: &Line| boot.alarms.iter().any(|a| a.line.said == line.said);
    let mut lines = boot.lines.iter().chain(&boot.order).map(|s| &s.line);
    if let Some(line) = lines.find(|l| alarm(&l.said) && !declared(l)) {
        return Some(format!("{:?} is an alarm: it belongs in alarms", line.said));
    }
    let other = boot.alarms.iter().find(|a| !alarm(&a.line.said));
    other.map(|a| format!("alarms: {:?} is no alarm: it belongs in lines", a.line.said))
}

fn alarm(line: &str) -> bool {
    let said = line.strip_prefix("port: ").unwrap_or(line);
    let failed = said.strip_prefix("TEST ").and_then(|l| l.split_once(' '));
    ["ERROR", "PANIC", MONITOR].iter().any(|start| said.starts_with(start))
        || failed.is_some_and(|(_, how)| how.starts_with("FAIL"))
        || TROUBLE
            .iter()
            .any(|(who, what)| said.starts_with(who) && said.contains(what))
}

fn many(times: usize) -> String {
    match times {
        0 => "never came".into(),
        1 => "came once".into(),
        n => format!("came {n} times"),
    }
}

impl Heard {
    fn ending(&self, ends: &Ends) -> Option<String> {
        let good = match ends {
            Ends::InOrder | Ends::Until(_) | Ends::ShutDown => self.code == 0,
            Ends::Refused => self.code == 1 && self.told.contains(REFUSED),
            Ends::Stopped => self.code == STOPPED,
            Ends::StillRunning => self.code == LATE && !self.told.contains(" in the firmware"),
        };
        if good {
            return None;
        }
        let why = self.told.lines().rfind(|l| l.starts_with("ERROR: "));
        let why = why.map(|l| l.split(" (serial: ").next().unwrap_or(l));
        Some(match (why, self.code) {
            (Some(why), _) => format!("the machine did not end as declared: {}", &why["ERROR: ".len()..]),
            (None, 0) => "the machine ended in order, and that was not to happen".into(),
            (None, code) => format!("the machine did not end as declared: status {code}"),
        })
    }

    fn starts(&self, boot: &Boot, bad: &mut Vec<String>) {
        let started: Vec<&String> = self.serial.iter().filter(|l| l.starts_with(STARTED)).collect();
        let panics = boot.alarms.iter().any(|a| a.line.said.starts_with("PANIC"));
        if boot.ends == Ends::Refused || started.is_empty() && panics {
            return;
        }
        let again = boot.machine.iter().any(|m| m == "reboot");
        if started.is_empty() || started.len() > 1 && !again {
            bad.push(format!("the kernel's start {}", many(started.len())));
        }
        let all = format!(" {} processors started in ", boot.smp);
        if let Some(other) = started.iter().find(|l| !l.contains(&all)) {
            bad.push(format!("not {} processors: {other}", boot.smp));
        }
        let asked = self.serial.iter().filter(|l| l.starts_with(SHUT)).count();
        if boot.ends == Ends::ShutDown && asked != started.len() {
            bad.push(format!("{SHUT} {}", many(asked)));
        }
        let ups = self.serial.iter().filter(|l| *l == UP).count();
        let must = boot.ends == Ends::InOrder && boot.root == INIT;
        if must && ups != 1 || ups > started.len() {
            bad.push(format!("{UP} {}", many(ups)));
        }
    }

    fn upto(&self, ends: &Ends) -> Vec<&String> {
        let cut = match ends {
            Ends::Until(line) => self.serial.iter().position(|l| line.is(l)).map(|at| at + 1),
            _ => None,
        };
        let serial = &self.serial[..cut.unwrap_or(self.serial.len())];
        serial.iter().chain(&self.beside).collect()
    }
}

fn tests(lines: &[&String], boot: &Boot, held: &mut Held, bad: &mut Vec<String>) {
    let mut passed: BTreeMap<&str, usize> = BTreeMap::new();
    for line in lines {
        let Some((name, how)) = line.strip_prefix("TEST ").map(|l| l.split_once(' ').unwrap_or((l, ""))) else {
            continue;
        };
        let time = how.strip_prefix("PASS (").and_then(|h| h.strip_suffix(" ms)"));
        if how == "PASS" || time.is_some_and(|t| t.parse::<u64>().is_ok()) {
            *passed.entry(name).or_default() += 1;
        } else if !alarm(line) {
            bad.push(line.to_string());
        }
    }
    match &boot.tests {
        Tests::Named(names) => {
            for name in names {
                match passed.remove(name.as_str()) {
                    Some(1) => (),
                    times => bad.push(format!("TEST {name} PASS {}", many(times.unwrap_or_default()))),
                }
            }
            let other = passed.keys().map(|name| format!("TEST {name} PASS is not declared"));
            bad.extend(other);
        }
        Tests::Announced(line) => {
            held.insert("tests".into(), passed.len().to_string());
            let announced = lines.iter().filter(|l| line.fits(l, held)).count();
            if announced != 1 {
                bad.push(format!(
                    "{} tests passed, and that number was not announced: {}",
                    passed.len(),
                    line.said
                ));
            }
            let twice = passed.iter().filter(|(_, times)| **times != 1);
            bad.extend(twice.map(|(name, times)| format!("TEST {name} PASS {}", many(*times))));
        }
    }
}

fn found(say: &Say, lines: &[&String], held: &mut Held, bad: &mut Vec<String>) -> Vec<usize> {
    let before = held.clone();
    let alike = lines.iter().filter(|l| say.line.fits(l, &mut before.clone())).count();
    let at = lines.iter().enumerate().filter(|(_, l)| say.line.fits(l, held));
    let at: Vec<usize> = at.map(|(n, _)| n).collect();
    if !(say.least..=say.most).contains(&at.len()) {
        bad.push(format!("{}: {}", many(at.len()), say.line.said));
    } else if alike != at.len() {
        bad.push(format!(
            "{}, and not with the same text: {}",
            many(alike),
            say.line.said
        ));
    }
    at
}

pub fn judge(boot: &Boot, passes: &[String], heard: &Heard, held: &mut Held) -> Vec<String> {
    let mut bad = Vec::new();
    let every = || heard.serial.iter().chain(&heard.beside);
    let lines = heard.upto(&boot.ends);
    let mut alarms: Vec<&String> = every().filter(|l| alarm(l)).collect();
    let mut missed = Vec::new();
    for say in &boot.alarms {
        for n in found(say, &alarms, held, &mut missed).into_iter().rev() {
            alarms.remove(n);
        }
    }
    bad.extend(alarms.iter().map(|l| format!("not declared: {l}")));
    bad.extend(heard.ending(&boot.ends));
    tests(&lines, boot, held, &mut bad);
    bad.append(&mut missed);
    for say in &boot.lines {
        found(say, &lines, held, &mut bad);
    }
    let (mut first, mut last) = (None, None);
    for say in &boot.order {
        let at = found(say, &lines, held, &mut bad);
        if at.first().is_some_and(|at| last > Some(*at) || first == Some(*at)) {
            bad.push(format!("came too early: {}", say.line.said));
        }
        first = at.first().copied().or(first);
        last = at.last().copied().or(last);
    }
    let said = |line: &Line| every().find(|l| line.is(l));
    bad.extend(
        boot.never
            .iter()
            .filter_map(said)
            .map(|l| format!("must never come: {l}")),
    );
    if let Ends::Until(line) = &boot.ends
        && !lines.iter().any(|l| line.fits(l, held))
    {
        bad.push(format!("the run did not reach: {}", line.said));
    }
    let rules = boot.on.iter().chain(&boot.typed).chain(&boot.port_typed);
    let silent = rules.filter(|(line, _)| said(line).is_none());
    bad.extend(silent.map(|(line, _)| format!("never came, so nothing was done: {}", line.said)));
    heard.starts(boot, &mut bad);
    if boot.ends == Ends::InOrder {
        for name in passes {
            let line = format!("init: {name} passed");
            let times = heard.serial.iter().filter(|l| **l == line).count();
            if times != 1 {
                bad.push(format!("{line} {}", many(times)));
            }
        }
    }
    bad
}

pub fn program(tests: &[String], good: bool, said: &str) -> Vec<String> {
    let mut left: Vec<&str> = said.lines().filter(|l| l.starts_with("TEST ")).collect();
    let mut bad = Vec::new();
    if !good {
        let mut lines = said.lines().skip_while(|l| !l.contains(" panicked at "));
        let place = lines.next().and_then(|l| l.split(" panicked at ").nth(1));
        let why = lines.next().or(said.lines().last()).unwrap_or("it said nothing");
        bad.push(format!(
            "the program failed: {why} ({})",
            place.unwrap_or("no panic").trim_end_matches(':')
        ));
    }
    for name in tests {
        let line = format!("TEST {name} PASS");
        let times = left.iter().filter(|l| **l == line).count();
        left.retain(|l| *l != line);
        if times != 1 {
            bad.push(format!("{line} {}", many(times)));
        }
    }
    bad.extend(left.iter().map(|l| format!("not declared: {l}")));
    bad
}

#[cfg(test)]
mod tests {
    use super::{Heard, LATE, REFUSED, STOPPED, judge, misplaced, program};
    use devtools::guests::{Boot, Ends, INIT, Say, Tests};
    use devtools::lines::{Held, Line};

    fn line(said: &str) -> Line {
        Line::read(said).unwrap()
    }

    fn say(said: &str, least: usize, most: usize) -> Say {
        let line = line(said);
        Say { line, least, most }
    }

    fn boot() -> Boot {
        Boot {
            root: INIT.into(),
            checks: vec!["disk".into()],
            smp: 2,
            timeout: 60,
            tests: Tests::Named(vec!["disk.read".into(), "disk.write".into()]),
            lines: vec![say("diskcheck: {n} blocks read", 1, 1)],
            ..Boot::default()
        }
    }

    const GOOD: &str = "kernel: boot: loader 1 us, kernel 1 us (the IOMMU 1 us), 2 processors started in 3 us
TEST disk.read PASS
diskcheck: 32 blocks read
TEST disk.write PASS (14 ms)
init: diskcheck passed
init: logd ended in order
BOOT OK
";

    fn heard(code: i32, told: &str, said: &str) -> Heard {
        Heard {
            code,
            told: told.into(),
            serial: said.lines().map(String::from).collect(),
            beside: Vec::new(),
        }
    }

    fn judged(boot: &Boot, heard: &Heard) -> Vec<String> {
        judge(boot, &["diskcheck".into()], heard, &mut Held::new())
    }

    fn faulty(boot: &Boot, heard: &Heard, why: &str) {
        let bad = judged(boot, heard);
        assert!(bad.iter().any(|b| b.contains(why)), "{why:?} is not in {bad:?}");
    }

    #[test]
    fn a_guest_that_does_all_it_declared_passes() {
        assert_eq!(judged(&boot(), &heard(0, "", GOOD)), [""; 0]);
    }

    #[test]
    fn a_guest_without_any_one_of_its_lines_fails() {
        for gone in GOOD.lines().filter(|l| !l.contains("logd")) {
            let said = GOOD.replace(&format!("{gone}\n"), "");
            assert!(!judged(&boot(), &heard(0, "", &said)).is_empty(), "without {gone}");
            let twice = GOOD.replace(gone, &format!("{gone}\n{gone}"));
            assert!(!judged(&boot(), &heard(0, "", &twice)).is_empty(), "twice {gone}");
        }
        assert!(!judged(&boot(), &heard(0, "", "")).is_empty());
    }

    #[test]
    fn what_no_declaration_names_is_a_failure() {
        for more in [
            "ERROR: diskcheck: a block was lost",
            "PANIC: kernel: out of memory",
            "AUDIT: init crash service=disk code=1",
            "kernel: device 00:04.0 was refused a read at 0x1000 (IOMMU fault reason 2)",
            "devmgr: virtio-blk for 00:01.0 started again",
            "devmgr: virtio-blk for 00:01.0 has failed 3 times in a row; started again in 400 ms",
            "devmgr: virtio-blk for 00:01.0 did not end in order (status 1)",
            "devmgr: virtio-blk did not end within 2000 ms; ended where it stood",
            "devmgr: cannot ask virtio-blk to end: Gone",
            "init: logd did not end in order",
            "init: logd did not end within 10 s; it is ended where it stands",
            "init: cannot ask logd to end; it is ended where it stands",
            "init: fsd ended asking to be started again, which only a driver's device needs: a failure",
            "volumes: partition 0x1005: its volume's process faulted (address 0x7f00, instruction 0x41e6da); the volume is closed",
            "TEST disk.other PASS",
            "TEST disk.read FAIL",
            "TEST disk.read PASS or so",
        ] {
            faulty(&boot(), &heard(0, "", &format!("{more}\n{GOOD}")), more);
        }
        let asked = "devmgr: restarting virtio-blk for 00:01.0, as asked";
        assert_eq!(judged(&boot(), &heard(0, "", &format!("{asked}\n{GOOD}"))), [""; 0]);
        let named = Boot {
            alarms: vec![say("ERROR: disk: {} is damaged", 1, 2)],
            ..boot()
        };
        let one = format!("ERROR: disk: 0x8 is damaged\n{GOOD}");
        assert_eq!(judged(&named, &heard(0, "", &one)), [""; 0]);
        faulty(&named, &heard(0, "", GOOD), "never came: ERROR: disk: {} is damaged");
        faulty(
            &named,
            &heard(0, "", &format!("ERROR: disk: worse\n{one}")),
            "ERROR: disk: worse",
        );
    }

    #[test]
    fn the_same_text_must_come_in_every_line_that_names_it() {
        let same = Boot {
            lines: vec![
                say("diskcheck: {n} blocks read", 1, 1),
                say("diskcheck: read {n} times", 1, 1),
            ],
            ..boot()
        };
        let good = format!("diskcheck: read 32 times\n{GOOD}");
        assert_eq!(judged(&same, &heard(0, "", &good)), [""; 0]);
        faulty(
            &same,
            &heard(0, "", &good.replace("read 32 times", "read 33 times")),
            "read {n} times",
        );
    }

    #[test]
    fn an_order_is_kept() {
        let first = "diskcheck: written 9 blocks";
        let order = Boot {
            order: vec![
                say("diskcheck: written {#} blocks", 1, 1),
                say("diskcheck: {#} blocks read", 1, 1),
            ],
            ..boot()
        };
        assert_eq!(judged(&order, &heard(0, "", &format!("{first}\n{GOOD}"))), [""; 0]);
        faulty(
            &order,
            &heard(0, "", &format!("{GOOD}{first}\n")),
            "came too early: diskcheck: {#} blocks read",
        );
    }

    #[test]
    fn a_line_that_must_never_come_fails_wherever_it_stands() {
        let never = Boot {
            never: vec![line("diskcheck: block {#} was lost")],
            ..boot()
        };
        assert_eq!(judged(&never, &heard(0, "", GOOD)), [""; 0]);
        faulty(
            &never,
            &heard(0, "", &format!("{GOOD}diskcheck: block 7 was lost\n")),
            "must never come",
        );
    }

    #[test]
    fn a_guest_that_ends_another_way_fails() {
        let late = "ERROR: qemu: timeout after 60s waiting for the guest to exit (serial: /x)\n";
        faulty(
            &boot(),
            &heard(LATE, late, GOOD),
            "did not end as declared: qemu: timeout after 60s",
        );
        faulty(&boot(), &heard(1, "", GOOD), "status 1");
        let refused = Boot {
            tests: Tests::Named(Vec::new()),
            lines: Vec::new(),
            alarms: vec![say(
                "ERROR: loader: the command line is not the one that was signed",
                1,
                1,
            )],
            ends: Ends::Refused,
            ..boot()
        };
        let said = "ERROR: loader: the command line is not the one that was signed\n";
        let told = format!("ERROR: qemu: {REFUSED}\n");
        assert_eq!(judged(&refused, &heard(1, &told, said)), [""; 0]);
        faulty(&refused, &heard(0, "", said), "the machine ended in order");
        faulty(&refused, &heard(1, "", said), "status 1");
    }

    #[test]
    fn a_machine_that_was_told_to_shut_down_did_so() {
        let shut = Boot {
            ends: Ends::ShutDown,
            ..boot()
        };
        let said = GOOD.replace("BOOT OK\n", "init: shutting down\n");
        assert_eq!(judged(&shut, &heard(0, "", &said)), [""; 0]);
        faulty(&shut, &heard(0, "", GOOD), "init: shutting down never came");
        faulty(&boot(), &heard(0, "", &said), "BOOT OK never came");
        for (ends, code) in [(Ends::Stopped, STOPPED), (Ends::StillRunning, LATE)] {
            let boot = Boot { ends, ..boot() };
            assert_eq!(judged(&boot, &heard(code, "", GOOD)), [""; 0]);
            faulty(&boot, &heard(0, "", GOOD), "the machine ended in order");
        }
    }

    #[test]
    fn a_run_that_is_cut_is_judged_up_to_the_line_that_cut_it() {
        let cut = Boot {
            ends: Ends::Until(line("TEST disk.write PASS")),
            ..boot()
        };
        let said = GOOD
            .replace(" (14 ms)", "")
            .replace("init: diskcheck passed\n", "TEST disk.more PASS\n");
        assert_eq!(judged(&cut, &heard(0, "", &said)), [""; 0]);
        faulty(
            &cut,
            &heard(0, "", &said.replace("TEST disk.write", "TEST disk.wri")),
            "did not reach",
        );
        faulty(&cut, &heard(0, "", &format!("{said}ERROR: late\n")), "ERROR: late");
    }

    #[test]
    fn a_line_that_should_have_been_answered_came() {
        let answered = |what: &str| (line(what), "device_del hot".to_string());
        let mut asks = boot();
        asks.on.push(answered("diskcheck: {#} blocks read"));
        assert_eq!(judged(&asks, &heard(0, "", GOOD)), [""; 0]);
        asks.port_typed.push(answered("diskcheck: ready to lose a disk"));
        faulty(
            &asks,
            &heard(0, "", GOOD),
            "so nothing was done: diskcheck: ready to lose a disk",
        );
    }

    #[test]
    fn every_processor_starts_and_the_machine_starts_once() {
        let fewer = GOOD.replace(" 2 processors", " 1 processors");
        faulty(&boot(), &heard(0, "", &fewer), "not 2 processors");
        faulty(
            &boot(),
            &heard(0, "", &format!("{GOOD}{GOOD}")),
            "the kernel's start came 2 times",
        );
    }

    #[test]
    fn what_was_said_beside_the_serial_line_is_judged_too() {
        let mut both = boot();
        both.lines.push(say("port:  accepted by the device {#} ns", 1, 1));
        let mut heard = heard(0, "", GOOD);
        faulty(&both, &heard, "never came: port: ");
        heard.beside.push("port:  accepted by the device 12 ns".into());
        assert_eq!(judged(&both, &heard), [""; 0]);
    }

    #[test]
    fn a_count_that_is_announced_is_the_count_that_passed() {
        let counted = Boot {
            tests: Tests::Announced(line("diskcheck: {tests} tests passed")),
            ..boot()
        };
        let good = format!("{GOOD}diskcheck: 2 tests passed\n");
        assert_eq!(judged(&counted, &heard(0, "", &good)), [""; 0]);
        faulty(
            &counted,
            &heard(0, "", &good.replace("TEST disk.read PASS\n", "")),
            "1 tests passed, and",
        );
        faulty(&counted, &heard(0, "", GOOD), "was not announced");
    }

    #[test]
    fn a_program_proves_each_of_its_tests_once_and_ends_well() {
        let tests = ["kept".to_string(), "cut".to_string()];
        let good = "TEST kept PASS\nsomething else\nTEST cut PASS\n";
        assert_eq!(program(&tests, true, good), [""; 0]);
        assert_eq!(program(&tests, true, "TEST kept PASS\n"), ["TEST cut PASS never came"]);
        let twice = format!("{good}TEST cut PASS\nTEST other PASS\n");
        let told = ["TEST cut PASS came 2 times", "not declared: TEST other PASS"];
        assert_eq!(program(&tests, true, &twice), told);
        let panic = "\nthread 'main' (7) panicked at examples/cut.rs:9:5:\na record was lost\nnote: run\n";
        let bad = program(&tests, false, &format!("{good}{panic}"));
        assert_eq!(bad, ["the program failed: a record was lost (examples/cut.rs:9:5)"]);
        assert_eq!(
            program(&[], false, ""),
            ["the program failed: it said nothing (no panic)"]
        );
    }

    #[test]
    fn an_alarm_is_declared_as_one_and_nothing_else_is() {
        let boot = |lines: &[&str], order: &[&str], alarms: &[&str]| {
            let all = |said: &[&str]| said.iter().map(|s| say(s, 1, 1)).collect();
            let (lines, order, alarms) = (all(lines), all(order), all(alarms));
            misplaced(&Boot {
                lines,
                order,
                alarms,
                ..boot()
            })
        };
        let there = |said: &str| Some(format!("{said:?} is an alarm: it belongs in alarms"));
        assert_eq!(boot(&["fine"], &["ERROR: {}"], &["ERROR: {}"]), None);
        assert_eq!(boot(&["ERROR: {}"], &[], &[]), there("ERROR: {}"));
        assert_eq!(boot(&[], &["fine", "PANIC: b"], &["ERROR: {}"]), there("PANIC: b"));
        assert_eq!(boot(&["devmgr: restarting {} for {}, as asked"], &[], &[]), None);
        let other = "alarms: \"WARNING: {}\" is no alarm: it belongs in lines";
        assert_eq!(boot(&[], &[], &["WARNING: {}"]), Some(other.into()));
    }
    #[test]
    fn a_failure_after_the_line_that_cut_the_run_is_one_too() {
        let cut = Boot {
            ends: Ends::Until(line("TEST disk.write PASS")),
            ..boot()
        };
        let said = GOOD.replace(" (14 ms)", "");
        assert_eq!(judged(&cut, &heard(0, "", &said)), [""; 0]);
        faulty(
            &cut,
            &heard(0, "", &format!("{said}TEST disk.more FAIL it lost\n")),
            "TEST disk.more FAIL",
        );
    }

    #[test]
    fn what_goes_wrong_on_the_second_console_goes_wrong() {
        for said in [
            "port: ERROR: shell: no such disk",
            "port: PANIC: x",
            "monitor: Error: no device is named hot",
        ] {
            let mut heard = heard(0, "", GOOD);
            heard.beside.push(said.into());
            faulty(&boot(), &heard, said);
            let named = Boot {
                alarms: vec![say(said, 1, 1)],
                ..boot()
            };
            assert_eq!(judged(&named, &heard), [""; 0]);
        }
    }

    #[test]
    fn one_line_is_not_two_of_an_order() {
        let order = Boot {
            order: vec![say("diskcheck: {}", 1, 9), say("diskcheck: {#} blocks read", 1, 1)],
            ..boot()
        };
        faulty(
            &order,
            &heard(0, "", GOOD),
            "came too early: diskcheck: {#} blocks read",
        );
        assert_eq!(
            judged(&order, &heard(0, "", &format!("diskcheck: begins\n{GOOD}"))),
            [""; 0]
        );
    }

    #[test]
    fn a_line_that_came_again_with_another_text_in_its_place_came_twice() {
        let again = GOOD.replace("diskcheck: 32", "diskcheck: 31 blocks read\ndiskcheck: 32");
        faulty(&boot(), &heard(0, "", &again), "diskcheck: {n} blocks read");
        let bound = Boot {
            lines: vec![
                say("diskcheck: read {n} times", 1, 1),
                say("diskcheck: {n} blocks read", 1, 1),
            ],
            ..boot()
        };
        assert_eq!(
            judged(&bound, &heard(0, "", &format!("diskcheck: read 32 times\n{again}"))),
            [""; 0]
        );
    }
}
