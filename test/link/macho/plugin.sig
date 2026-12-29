//! A bundle that `opens_plugin.sig` loads (ci/test-macho.sh).

/// Defined in the program.
extern fn hostFunction(value: u32) u32;
extern var host_variable: u32;

export fn pluginEntry() u32 {
    host_variable += 1;
    return hostFunction(20) + pluginSecret();
}

/// Not exported: `-exported_symbol` names only `pluginEntry` and the alias.
export fn pluginSecret() u32 {
    return 2;
}
