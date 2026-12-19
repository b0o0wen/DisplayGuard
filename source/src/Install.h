// Where the guard keeps its files, and installing / removing the login item.
@import Foundation;

#define DISPLAYGUARD_VERSION "0.2.1"

NSString *SupportDirectory(void);          // ~/Library/Application Support/DisplayGuard
NSString *StateFilePath(void);             // saved window layout and detection state
NSString *SocketPath(void);                // control channel of the running watcher
NSString *LogFilePath(void);               // ~/Library/Logs/DisplayGuard/displayguard.log
NSString *PermissionRequestPath(void);     // marker: ask for Accessibility the next time the watcher starts
NSString *LaunchAgentLabel(void);          // local.displayguard.watch
NSString *LaunchAgentPath(void);           // ~/Library/LaunchAgents/<label>.plist
NSString *InstalledAppBundlePath(void);    // ~/Applications/DisplayGuard.app

// Copies the running app to ~/Applications, installs and starts the login item. requestPermission makes the watcher ask for
// the Accessibility permission with the system dialog. The text to show the user goes to *notes; returns NO on failure.
BOOL InstallSetup(BOOL openSettings, BOOL requestPermission, NSDictionary *calibration, NSString **notes);

// Stops the watcher and removes the login item. With purge the app copy, the saved state and the logs go as well.
BOOL InstallUninstall(BOOL purge, NSString **notes);

// Whether the login item file exists.
BOOL InstallIsInstalled(void);
