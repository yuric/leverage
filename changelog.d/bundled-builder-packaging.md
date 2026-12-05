### Fixed

- Mac builds that bundle their own image tools now ask you to reinstall
  Leverage if a required executable is missing or lacks permission to run.
- A deploy whose approved image is missing or damaged on this Mac now asks
  you to send the task back for rework before any upload starts, in Mac
  builds that bundle their own image tools.
- Rebuilding an app whose kept image on this Mac was damaged now replaces
  it instead of failing every build.

### Security

- The helper removes build and upload folders left behind when it stopped
  unexpectedly, including a registry password an upload wrote there, when
  it next starts.
