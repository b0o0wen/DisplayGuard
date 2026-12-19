// Rolling text log, safe to call from any thread. Lines go to the log file and, when enabled, to stdout.
@import Foundation;

// Opens (creating if needed) the log file. toStdout mirrors every line to stdout.
void LogOpen(NSString *path, BOOL toStdout);

// Logs one line with a local-time stamp.
void LogLine(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

// Path of the open log file, nil when none is open.
NSString *LogPath(void);
