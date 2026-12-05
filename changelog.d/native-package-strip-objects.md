### Fixed

- The public Mac build no longer packs the object files and debug symbols
  that Ruby's build leaves in its tree, which Apple's notarization refuses
  as unsigned code, and its packaging stops on any Mach-O file it would
  leave unsigned.
