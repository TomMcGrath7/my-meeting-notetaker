// Everything that talks to macOS: microphone use, sound, the calendar, permissions, sleep.
// On Linux only the rules of this module are built, so that its tests run there too; what calls macOS is behind
// `#if os(macOS)` and has to be tried on a Mac.
