## ADDED Requirements

### Requirement: Item operation feedback
The app SHALL show progress and prevent overlapping writes to queued items while allowing unrelated items to remain usable.

#### Scenario: A bulk operation is paused
- **WHEN** the user presses Pause during a server request
- **THEN** the next request waits until Resume and Cancel discards the remaining queue

#### Scenario: Another device finishes
- **WHEN** the app receives a valid completion for the same unlocked vault
- **THEN** it clears that source’s read-only state and requests a server sync
