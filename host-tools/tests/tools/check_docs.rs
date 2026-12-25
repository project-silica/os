use crate::bench::Bench;
use std::fs;
use std::process::Command;

fn documented(name: &str) -> Bench {
    let b = Bench::new(name);
    b.write(
        "ws/spec/UNSAFE_MODULES.md",
        "# Unsafe\n\n| Repo | Path | Why |\n| --- | --- | --- |\n| kernel | `kernel/arch/` | HAL |\n",
    );
    b.write("ws/examples/demo.rs", "fn main() {}\n");
    b.write(
        "ws/docs/deep/GUIDE.md",
        "# Guide\n\n```rust file=examples/demo.rs\nfn main() {}\n```\n",
    );
    b
}

fn one_error(b: &Bench, what: &str) {
    let ran = b.run(&["check-docs"]);
    assert_eq!((ran.code, ran.out.matches("ERROR:").count()), (1, 1), "{}", ran.out);
    assert!(ran.out.contains(what), "{what:?} in {}", ran.out);
}

fn right(b: &Bench) {
    let ran = b.run(&["check-docs"]);
    assert_eq!((ran.code, ran.out.as_str()), (0, "CHECK-DOCS: OK\n"));
}

#[test]
fn the_unsafe_list_is_a_table_with_paths() {
    let b = documented("docs-unsafe");
    right(&b);
    let list = b.at("ws/spec/UNSAFE_MODULES.md");
    let good = fs::read_to_string(&list).unwrap();
    for (row, why) in [
        ("| kernel | no-backticks | why |\n", "missing backticked path"),
        ("| Kernel! | `a/` | why |\n", "invalid repo name"),
        ("| kernel | `a/`\n", "expected 3 table columns"),
    ] {
        fs::write(&list, format!("{good}{row}")).unwrap();
        one_error(&b, why);
    }
    fs::write(&list, "# Unsafe\n").unwrap();
    one_error(&b, "missing markdown table header");
    fs::remove_file(&list).unwrap();
    one_error(&b, "spec/UNSAFE_MODULES.md: missing");
}

#[test]
fn a_source_shown_in_a_document_is_the_source() {
    let b = documented("docs-copies");
    b.write("ws/examples/demo.rs", "fn main() { let _ = 1; }\n");
    one_error(
        &b,
        "docs/deep/GUIDE.md: line 3: the block differs from examples/demo.rs",
    );
    fs::remove_file(b.at("ws/examples/demo.rs")).unwrap();
    one_error(&b, "no such file");
}

#[test]
fn a_document_that_is_named_exists() {
    let b = documented("docs-names");
    let gone = ["spec/", "GONE.md"].concat();
    b.write(
        "ws/kernel/a.rs",
        &format!("fn a() {{}}\n`{gone}`\nspec/UNSAFE_MODULES.md\n"),
    );
    b.write("ws/kernel/vendor/x/y", &gone);
    for args in [&["init", "-q"][..], &["add", "a.rs", "vendor"]] {
        assert!(
            Command::new("git")
                .args(args)
                .current_dir(b.at("ws/kernel"))
                .status()
                .unwrap()
                .success()
        );
    }
    one_error(&b, &format!("kernel/a.rs:2: names {gone}, which does not exist"));
}

#[test]
fn an_argument_is_refused() {
    assert_eq!(documented("docs-refuses").run(&["check-docs", "bogus"]).code, 2);
}
