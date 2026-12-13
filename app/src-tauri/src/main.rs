// No console window behind the app on Windows.
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

fn main() {
    // ssh runs this same program to ask for a password while pulling a backup.
    if let Some(code) = migration_assistant_lib::askpass::helper() {
        std::process::exit(code);
    }
    migration_assistant_lib::run()
}
