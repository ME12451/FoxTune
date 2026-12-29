import 'package:foxtune_ini/foxtune_ini.dart';
import 'package:foxtune_protocol/foxtune_protocol.dart';

/// A profile cannot record any of the channels the ECU currently supplies.
/// The worker sends this description across the isolate as text.
class EmptyLogProfileException implements Exception {
  const EmptyLogProfileException();

  @override
  String toString() => 'None of the selected channels are available.';
}

/// Formats realtime samples as a MegaLogViewer-compatible `.msl` log.
///
/// `.msl` is a tab-separated text file: quoted banner lines, a row of
/// column headings, a row of units, then one row per sample.
///
/// Which columns appear, what they are called and how they are formatted all
/// come from the definition's `[Datalog]` section rather than from FoxTune,
/// because tools like MegaLogViewer key off specific column names.
class MslLogWriter {
  MslLogWriter._({
    required this.signature,
    required this.columns,
    required this.units,
    required this.dropped,
    required this.channelRates,
  });

  /// Builds a writer for [definition].
  ///
  /// Columns are decided once, up front:
  ///
  /// * an entry whose `[Datalog]` condition evaluates to false is left out, so
  ///   a log does not carry columns for hardware that is not fitted;
  /// * an entry that cannot produce a value from [probe] is also left out,
  ///   rather than writing a column that would be blank for the whole log.
  ///
  /// Everything excluded is listed in [dropped] so it is visible rather than
  /// quietly missing.
  ///
  /// A nonempty [channelRates] selects a profile. Throws
  /// [EmptyLogProfileException] if no enabled channel survives the probe.
  factory MslLogWriter.forDefinition(
    IniDocument definition, {
    RealtimeSnapshot? probe,
    double? Function(String name)? constantResolver,
    Map<String, int> channelRates = const {},
  }) {
    final columns = <IniDatalogEntry>[];
    final dropped = <String>[];
    final recordedRates = <String, int>{};

    for (final entry in definition.datalog) {
      final rate = channelRates[entry.channel];
      if (entry.channel != _timeChannel &&
          channelRates.isNotEmpty &&
          (rate == null || rate <= 0)) {
        continue;
      }
      final condition = entry.condition;
      if (condition != null) {
        final compiled = CompiledExpression.tryCompile(condition);
        // An unevaluable condition is kept: better an extra column than a
        // silently missing one.
        final result = compiled
            ?.evaluate((name) => probe?[name] ?? constantResolver?.call(name));
        if (result != null && result == 0) {
          dropped.add(entry.channel);
          continue;
        }
      }

      if (probe != null &&
          entry.channel != _timeChannel &&
          probe[entry.channel] == null) {
        dropped.add(entry.channel);
        continue;
      }
      columns.add(entry);
      if (entry.channel != _timeChannel && rate != null) {
        recordedRates[entry.channel] = rate;
      }
    }

    if (channelRates.isNotEmpty && recordedRates.isEmpty) {
      throw const EmptyLogProfileException();
    }

    return MslLogWriter._(
      signature: definition.identity.signature ?? 'unknown',
      columns: columns,
      units: {
        for (final entry in columns)
          entry.channel: definition.outputChannels.channelNamed(entry.channel)
                  is IniScalarField
              ? (definition.outputChannels.channelNamed(entry.channel)!
                      as IniScalarField)
                  .units
              : _computedUnits(definition, entry.channel),
      },
      dropped: dropped,
      channelRates: recordedRates,
    );
  }

  /// The `time` column is supplied by the recorder's own clock, not the ECU.
  static const String _timeChannel = 'time';

  /// Signature written into the log banner.
  final String signature;

  /// Columns actually written, in order.
  final List<IniDatalogEntry> columns;

  /// Units per channel, for the units row.
  final Map<String, String> units;

  /// Channels excluded, and why they would have been blank.
  final List<String> dropped;

  /// Profile rates for columns that survived the probe, excluding the clock.
  final Map<String, int> channelRates;

  /// The clock and the fastest group get a fresh sample on every row.
  late final int? rowRate = channelRates.isEmpty
      ? null
      : channelRates.values.reduce((a, b) => a > b ? a : b);

  /// A profile can select just one of several channels with the same label.
  /// Give each column's identifier and rate in order, leaving the headings
  /// other log viewers use untouched.
  static const profilePrefix = 'FoxTune profile Hz: ';

  /// Units for a computed channel: its own, or its gauge's where it declares
  /// none.
  ///
  /// Speeduino's `coolant` and `iat` give none, and whether they are Celsius
  /// or Fahrenheit depends on how the definition was read. A log that says
  /// which is one a replay can check against the definition it is read with.
  static String _computedUnits(IniDocument definition, String channel) {
    final own = definition.outputChannels.computedNamed(channel)?.units ?? '';
    if (own.isNotEmpty) return own;
    return definition.gaugeForChannel(channel)?.units ?? '';
  }

  /// The header lines, newline-terminated.
  String header({DateTime? capturedAt}) {
    final when = capturedAt ?? DateTime.now();
    final buffer = StringBuffer()
      ..writeln('"$signature"')
      ..writeln('"Capture Date: ${when.toUtc().toIso8601String()}"');
    if (rowRate case final fastest?) {
      final rates = [
        for (final c in columns)
          '${c.channel}=${channelRates[c.channel] ?? fastest}',
      ];
      buffer.writeln('"$profilePrefix${rates.join(' ')}"');
    }
    buffer
      ..writeln([for (final c in columns) c.label].join('\t'))
      ..writeln([for (final c in columns) units[c.channel] ?? ''].join('\t'));
    return buffer.toString();
  }

  /// One data row for [snapshot], newline-terminated.
  ///
  /// [elapsed] is the time since recording began, which is what the `Time`
  /// column means in a log - the ECU's own clock is not a wall clock.
  String row(
    RealtimeSnapshot snapshot,
    Duration elapsed, {
    Map<String, double?>? heldValues,
  }) {
    final cells = <String>[];
    for (final column in columns) {
      if (column.channel == _timeChannel) {
        cells.add((elapsed.inMicroseconds / 1000000)
            .toStringAsFixed(column.decimals));
        continue;
      }
      final value = heldValues == null
          ? snapshot[column.channel]
          : heldValues[column.channel];
      if (value == null || !value.isFinite) {
        // Blank rather than a fabricated zero: an absent reading is not a
        // reading of zero, and a plot should show the gap.
        cells.add('');
        continue;
      }
      cells.add(column.type == IniDatalogType.integer
          ? value.round().toString()
          : value.toStringAsFixed(column.decimals));
    }
    return '${cells.join('\t')}\n';
  }
}
