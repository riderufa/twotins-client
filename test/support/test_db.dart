import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:messenger/storage/app_db.dart';

bool _initialized = false;

/// Plain SQLite through FFI instead of SQLCipher (the password is ignored).
/// Pass `inMemoryDatabasePath`-style paths or real files in a temp directory.
Future<Database> ffiOpener(
  String path,
  String password, {
  required int version,
  required OnDatabaseCreateFn onCreate,
  OnDatabaseVersionChangeFn? onUpgrade,
  OnDatabaseVersionChangeFn? onDowngrade,
}) {
  if (!_initialized) {
    sqfliteFfiInit();
    _initialized = true;
  }
  return databaseFactoryFfi.openDatabase(path,
      options: OpenDatabaseOptions(
        version: version,
        onCreate: onCreate,
        onUpgrade: onUpgrade,
        onDowngrade: onDowngrade,
        singleInstance: false,
      ));
}

/// Type check: the test opener must fit the production signature.
const DbOpener ffiDbOpener = ffiOpener;
