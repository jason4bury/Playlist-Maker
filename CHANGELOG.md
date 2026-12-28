# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), with versions numbered
`<major>.<minor>` and a two-digit minor (v1.00, v1.01 ... v1.10) to match the release folder names.

## [Unreleased]

## [1.12] - 2026-12-28

### Added
- **F1** opens Help, like the other Home apps. The Help button says so when you point at it.

## [1.11] - 2026-12-27

### Changed
- **Help** has a new look, like Download Queue Board's: buttons along the top for each topic (Getting started, Your playlists, Which playlists, Saving, Music servers and More), a big title for the page, headings in the app's colour, and lists with bullets and numbers so the steps are easier to follow. The wording is the same, just grouped into pages.

## [1.10] - 2026-12-26

### Changed
- Behind the scenes only: notes in the code now explain each place where the app ignores a problem on purpose (for example when it can't read the Windows light or dark setting, it simply uses the light look). Nothing works differently.
- Easier-to-see scrollbars in the light look: the scrollbar handle is darker, so it stands out from the page. The dark look is unchanged.

## [1.09] - 2026-12-25

### Added
- **Clear** button beside the search box above the playlists (Esc does the same) and beside the song search in New playlist.

## [1.08] - 2026-12-25

### Changed
- **Help** now names every button: Add all shown, Decades and Decade and genre mixes.

## [1.07] - 2026-12-13

### Changed
- Choosing a folder now opens Windows' own Explorer-style folder window (Quick access, search, New folder and a Select Folder button) instead of the old "Browse For Folder" tree. It still opens on the folder already set, or the nearest one above it that still exists.

## [1.06] - 2026-12-07

### Fixed
- The taskbar and title bar icon is sharp and full size: Windows now gets every size of the icon, not just the small one.

## [1.05] - 2026-12-01
### Changed
- **Help** names Open playlists folder, and Look starts on its own line again.

## [1.04] - 2026-11-29

### Added
- Subsonic (or Airsonic) as a fourth music server: each playlist is written as an .m3u file in its playlists folder, with the songs as Subsonic sees them, and Subsonic loads it by itself. Only playlists sent from here are changed or removed there.

## [1.03] - 2026-11-29

### Added
- Music servers: each Save playlists can send the playlists to Gonic, Jellyfin and Plex too, so they play in the servers' own apps (on a phone too). Gonic gets .m3u files in its playlists folder; Jellyfin and Plex get them through their web APIs, songs matched by their files. Choose which kinds to send, and give each server your music folders as it sees them. Test and Check buttons show what each server finds. Only playlists sent from here are ever changed or removed on a server.
- Jellyfin API keys and Plex tokens are kept encrypted for your Windows user.

## [1.02] - 2026-11-28

### Added
- Remove from list: take an imported playlist off the list (pick it and press Remove from list or the Delete key, or use the button in its song list) without deleting its playlist file. Playlist Maker stops managing that file, so later saves leave it alone.

### Changed
- Remove import is now Remove from list and keeps the playlist file. Before, the next save sent it to the Recycle Bin.

### Fixed
- The Import playlists... tooltip now lists .zpl too.

## [1.01] - 2026-11-25

### Added
- New playlist...: make your own playlists by searching your songs (artist, title, album, year or genre), adding them, putting them in order and naming them. They show under My playlists and are saved with the others; double-click one to change or delete it.

## [1.00] - 2026-11-25
First release.

### Added
- Reads the tags of the MP3s in your music folders (ID3v2.2, 2.3, 2.4 and ID3v1) and each song's running time, four files at a time in the background, with a Stop button.
- Makes a playlist for each decade, genre and artist, and decade-and-genre mixes, with a smallest-playlist size. Songs before 1950 share a "Before 1950" playlist and songs from 2010 on a "2010 onwards" one; original years count for decades; "feat." guests and Various Artists get no artist playlist.
- Genre groups (Dance floor, Chill, All Rock, Soul & Funk, Jazz & Swing, Ballads), edited in their own window.
- Shuffles of any number of songs (10, 15, 25, 50, 100, 250 by default), a fresh pick each save.
- Leave out songs of chosen genres (Spoken Word, Speech, Comedy, Trailer, Audiobook, Podcast by default).
- A list of the playlists before saving: songs, running time, and new, changed or up to date. Filter by kind, search, and double-click for the songs.
- Relative paths (with \ or /) or full paths; .m3u8 (UTF-8) or .m3u; saved in a folder you choose (asked on the first save) or in a folder inside each music folder.
- Only changed playlists are rewritten; old ones no longer wanted go to the Recycle Bin; same-named playlists made by something else are only replaced if you say so.
- Import playlists you already have (.m3u, .m3u8, .pls, .wpl, .zpl, .xspf): songs are matched by path, by the same folders on another drive or NAS, or by artist and title; the ones not found are listed. Imported playlists keep their order and are saved with the others.
- A tag cache, so later reads only open new and changed files.
- Songs missing a year, genre or artist are counted and can be listed.
- Light, dark and Follow Windows looks, Help and an About box.
