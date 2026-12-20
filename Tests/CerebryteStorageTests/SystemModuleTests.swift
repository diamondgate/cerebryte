import CSQLite
import Testing

#if canImport(SQLite3)
  import SQLite3

  // The macOS SDK has its own SQLite3 module over the same header. Importing both in one file must build,
  // and both must name the one system library.
  @Test(.timeLimit(.minutes(1)), .diagRecorded) func ourModuleMapCoexistsWithTheSDKModule() {
    #expect(CSQLite.sqlite3_libversion_number() == SQLite3.sqlite3_libversion_number())
  }
#endif

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theSystemLibraryIsLinked() {
  #expect(CSQLite.sqlite3_libversion_number() >= 3_037_000)
}
