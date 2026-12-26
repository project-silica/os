use crate::bench::{Bench, Ran, git, rust_homes};
use std::fs;

const TERMINAL: &str = "ws/idl/protocols/silica/console/terminal.idl";

struct Shop {
    b: Bench,
    shipped: String,
    terminal: String,
}

impl Shop {
    fn new(name: &str) -> Shop {
        let mut b = Bench::new(name);
        b.env = rust_homes();
        let idl = concat!(env!("CARGO_MANIFEST_DIR"), "/../../idl");
        git(&b.dir, &["clone", "-q", "--local", idl, "ws/idl"]);
        git(&b.at("ws"), &["init", "-q"]);
        b.write("ws/MILESTONE", "5\n");
        let shipped = git(&b.at("ws/idl"), &["rev-parse", "HEAD"]);
        let terminal = fs::read_to_string(b.at(TERMINAL)).unwrap();
        let shop = Shop { b, shipped, terminal };
        shop.pin(&shop.shipped, &shop.shipped);
        shop
    }

    fn pin(&self, shipped: &str, integrated: &str) {
        let text = |pin: &str| format!("[repos.idl]\ngroup = \"core\"\ncommit = \"{pin}\"\n");
        let ws = self.b.at("ws");
        self.b.write("ws/workspace.toml", &text(shipped));
        git(&ws, &["add", "workspace.toml"]);
        git(&ws, &["commit", "-q", "--allow-empty", "-m", "shipped"]);
        git(&ws, &["update-ref", "refs/remotes/origin/main", "HEAD"]);
        self.b.write("ws/workspace.toml", &text(integrated));
    }

    fn commit(&self, what: &str) -> String {
        let idl = self.b.at("ws/idl");
        git(&idl, &["commit", "-qam", what]);
        git(&idl, &["rev-parse", "HEAD"])
    }

    fn retired(&self) -> String {
        let mut text = String::new();
        for line in self.terminal.lines() {
            if let Some(ordinal) = line.split_once('@').and_then(|(_, l)| l.split(' ').next()) {
                text.push_str(&format!("    reserved @{ordinal};\n"));
            } else {
                text.push_str(&line.replace("version 2", "version 99"));
                text.push('\n');
            }
        }
        text
    }

    fn check(&self) -> Ran {
        self.b.run(&["check-protocols"])
    }

    fn right(&self, pins: &[&str]) {
        let ran = self.check();
        assert_eq!(ran.code, 0, "{}", ran.out);
        let said: Vec<&str> = ran.out.lines().filter(|l| l.starts_with("protocols: ")).collect();
        assert_eq!(said.len(), pins.len(), "{}", ran.out);
        for (line, pin) in said.iter().zip(pins) {
            let end = format!(" compatible with {pin} (retirements allowed until M9)");
            assert!(line.ends_with(&end), "{pin} in {line}");
        }
    }

    fn wrong(&self, code: i32, says: &str) {
        let ran = self.check();
        assert_eq!(ran.code, code, "{}", ran.out);
        assert!(ran.out.contains(says), "{says:?} in {}", ran.out);
        assert!(ran.out.contains("ERROR"), "{}", ran.out);
    }
}

#[test]
fn a_published_protocol_keeps_its_ordinals_and_its_file() {
    let shop = Shop::new("protocols-kept");
    shop.right(&[&shop.shipped]);
    shop.b
        .write(TERMINAL, &shop.terminal.replace("write @1 (", "write @99 ("));
    shop.wrong(1, "ordinal");
    fs::remove_file(shop.b.at(TERMINAL)).unwrap();
    shop.wrong(2, "terminal.idl, published at");
    assert_eq!(fs::read_dir(shop.b.at("ws/target/runs")).unwrap().count(), 0);
}

#[test]
fn a_protocol_retires_whole_before_m9_and_its_ordinals_stay_taken() {
    let shop = Shop::new("protocols-retired");
    shop.b.write(TERMINAL, &shop.retired());
    shop.right(&[&shop.shipped]);
    shop.b.write("ws/MILESTONE", "9\n");
    shop.wrong(1, "method `size` removed");
    shop.b.write("ws/MILESTONE", "5\n");
    let retired = shop.commit("retire terminal");
    shop.pin(&retired, &shop.shipped);
    shop.right(&[&retired, &shop.shipped]);
    let again = "protocol silica.console.Terminal version 1 {\n    scribble @1 (data: bytes) -> ();\n}\n";
    shop.b.write(TERMINAL, again);
    shop.wrong(1, "reserved @1");
}

#[test]
fn a_pin_that_moves_is_held_to_the_published_one_as_well() {
    let shop = Shop::new("protocols-integrated");
    let more = shop
        .terminal
        .replace("version 2", "version 3")
        .replace("size @3 (", "extent @4 () -> ();\n\n    size @3 (");
    shop.b.write(TERMINAL, &more);
    let integrated = shop.commit("one method more");
    shop.pin(&shop.shipped, &integrated);
    shop.right(&[&shop.shipped, &integrated]);
    shop.b.write(TERMINAL, &shop.terminal.replace("version 2", "version 4"));
    shop.wrong(1, "ordinal");
}

#[test]
fn what_cannot_be_checked_is_an_error() {
    let shop = Shop::new("protocols-cannot");
    let idl = shop.b.at("ws/idl");
    for pins in [[shop.shipped.as_str(), "main"], ["", shop.shipped.as_str()]] {
        shop.pin(pins[0], pins[1]);
        shop.wrong(2, "idl needs one whole commit");
    }
    let unknown = "0123456789".repeat(4);
    shop.pin(&unknown, &unknown);
    shop.wrong(2, &unknown);
    shop.pin(&shop.shipped, &shop.shipped);
    shop.b.write("ws/MILESTONE", "\n");
    shop.wrong(2, "no milestone in");
    shop.b.write("ws/MILESTONE", "5\n");
    git(&idl, &["rm", "-rq", "protocols/silica"]);
    let none = shop.commit("no protocols");
    shop.wrong(2, "no current protocols under");
    shop.b.write(TERMINAL, &shop.terminal);
    shop.pin(&none, &none);
    shop.wrong(2, "no published protocols at");
    shop.b.write("ws/idl/idlc/src/main.rs", "fn main() { broken }\n");
    let ran = shop.check();
    assert_eq!(
        (ran.code, ran.out.contains("cannot find value `broken`")),
        (1, true),
        "{}",
        ran.out
    );
    assert_eq!(shop.b.run(&["check-protocols", "--bogus"]).code, 2);
}
