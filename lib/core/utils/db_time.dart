/// Times in the database are UTC; the app shows the device's local time.

/// Reads a database (or saved) time as local time.
DateTime? parseDbTime(Object? value) => value == null ? null : DateTime.tryParse(value.toString())?.toLocal();

/// Writes a time for the database. A local time sent without its zone would be
/// stored as if it were UTC (5½ hours ahead in India).
String dbTime(DateTime time) => time.toUtc().toIso8601String();
