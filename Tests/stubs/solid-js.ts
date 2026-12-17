// Minimal stand-in for solid-js so the TUI part can run under node:test without JSX or a reactive runtime.
export const owner = { cleanups: [] as Array<() => void> };
export function createEffect(effect: () => void) { effect(); }
export function onCleanup(cleanup: () => void) { owner.cleanups.push(cleanup); }
export function untrack<T>(read: () => T): T { return read(); }
