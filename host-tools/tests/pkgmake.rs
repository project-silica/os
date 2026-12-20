//! Exercise the installed command interface, including its failure status.
use std::fs;
use std::process::Command;

#[test]
fn verify_binds_the_entire_tree_name_and_signer() {
    let root = std::env::temp_dir().join(format!("pkgmake-test-{}", std::process::id()));
    fs::create_dir(&root).unwrap();
    let run = |args: &[&str], success| {
        let result = Command::new(env!("CARGO_BIN_EXE_pkgmake"))
            .current_dir(&root)
            .args(args)
            .output()
            .unwrap();
        assert_eq!(
            result.status.code(),
            Some(if success { 0 } else { 1 }),
            "{args:?}: {}",
            String::from_utf8_lossy(&result.stderr)
        );
        if !success {
            assert!(result.stdout.is_empty());
            assert!(result.stderr.starts_with(b"ERROR: pkgmake: "));
            assert!(!result.stderr.starts_with(b"ERROR: pkgmake: usage:"));
        }
        result.stdout
    };
    let file = root.join("src/bin/child");
    fs::create_dir_all(file.parent().unwrap()).unwrap();
    fs::write(&file, [7; 65537]).unwrap();
    fs::write(root.join("src/empty"), []).unwrap();
    for (seed, key, value) in [("seed", "keys", 1), ("other", "other-keys", 2)] {
        fs::write(root.join(seed), [value; 32]).unwrap();
        run(&["keys", seed, key], true);
        fs::remove_file(root.join(seed)).unwrap();
    }
    fs::write(root.join("seed"), [1; 32]).unwrap();
    let id = run(&["bundle", "seed", "example", "src", "manifest", "sig"], true);
    fs::remove_file(root.join("seed")).unwrap();
    let verify = ["verify", "keys", "example", "src", "manifest", "sig"];
    run(&["verify", "other-keys", "example", "src", "manifest", "sig"], false);
    run(&["verify", "keys", "other", "src", "manifest", "sig"], false);
    assert_eq!(run(&verify, true), id);
    fs::write(&file, [8; 65537]).unwrap();
    run(&verify, false);
    fs::write(&file, [7; 65537]).unwrap();
    fs::write(root.join("src/extra"), []).unwrap();
    run(&verify, false);
    fs::remove_file(root.join("src/extra")).unwrap();
    fs::remove_file(root.join("src/empty")).unwrap();
    run(&verify, false);
    fs::write(root.join("src/empty"), []).unwrap();
    for name in ["sig", "keys", "manifest"] {
        let path = root.join(name);
        let original = fs::read(&path).unwrap();
        let mut altered = original.clone();
        altered[0] ^= 1;
        fs::write(&path, &altered).unwrap();
        run(&verify, false);
        fs::write(&path, &original[..original.len() - 1]).unwrap();
        run(&verify, false);
        fs::write(&path, [&original[..], &[0]].concat()).unwrap();
        run(&verify, false);
        fs::write(&path, original).unwrap();
    }
    assert_eq!(run(&verify, true), id);
    fs::remove_dir_all(root).unwrap();
}
