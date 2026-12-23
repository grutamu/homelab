package main

import (
	"bufio"
	"errors"
	"fmt"
	"os"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
)

// settings is the subset of immich-kiosk's config.yaml that frame mode honours.
type settings struct {
	albums        []string
	every         time.Duration
	split         bool
	showArchived  bool
	timeLayout    string // empty: hidden
	dateLayout    string // empty: hidden
	imgDateLayout string // empty: hidden
	imgAlbum      bool
	imgPlace      bool
	hideCountries []string
	ignored       []string // set in the config, but not supported here
}

var (
	keyLine     = regexp.MustCompile(`^([a-z_]+):\s*([^#]*)`)
	itemLine    = regexp.MustCompile(`^\s*-\s*["']?([^"'#]+?)["']?\s*(?:#.*)?$`)
	placeholder = regexp.MustCompile(`^([A-Z]+_ID|TAG_VALUE|YYYY-MM-DD_to_YYYY-MM-DD|country to hide)$`)
	uuid        = regexp.MustCompile(`^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$`)
	dateToken   = regexp.MustCompile(`dddd|ddd|YYYY|YY|MMMM|MMM|MM|M|DD|D`)
)

var goToken = map[string]string{
	"dddd": "Monday", "ddd": "Mon", "YYYY": "2006", "YY": "06", "MMMM": "January",
	"MMM": "Jan", "MM": "01", "M": "1", "DD": "02", "D": "2",
}

func goDate(format string) string {
	return dateToken.ReplaceAllStringFunc(format, func(t string) string { return goToken[t] })
}

// readSettings reads top-level scalars and lists only; that is all the keys
// below use, and it keeps a YAML library out of the binary.
func readSettings(path string) (settings, error) {
	f, err := os.Open(path)
	if err != nil {
		return settings{}, err
	}
	defer f.Close()
	val, list, key := map[string]string{}, map[string][]string{}, ""
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		if m := keyLine.FindStringSubmatch(sc.Text()); m != nil {
			key = m[1]
			val[key] = strings.Trim(strings.TrimSpace(m[2]), `"'`)
		} else if m := itemLine.FindStringSubmatch(sc.Text()); m != nil && !placeholder.MatchString(m[1]) {
			list[key] = append(list[key], m[1])
		}
	}
	if err := sc.Err(); err != nil {
		return settings{}, err
	}

	on := func(k string) bool { return val[k] == "true" }
	or := func(k, def string) string {
		if val[k] != "" {
			return val[k]
		}
		return def
	}
	s := settings{
		every:         time.Minute,
		split:         val["layout"] == "splitview",
		showArchived:  on("show_archived"),
		imgAlbum:      on("show_album_name"),
		imgPlace:      on("show_image_location"),
		hideCountries: list["hide_countries"],
	}
	if n, err := strconv.Atoi(val["duration"]); err == nil && n > 60 {
		s.every = time.Duration((n+59)/60) * time.Minute // photos change on the minute
	}
	if on("show_time") {
		s.timeLayout = "15:04"
		if val["time_format"] == "12" {
			s.timeLayout = "3:04"
			if val["show_am_pm"] != "false" {
				s.timeLayout = "3:04 PM"
			}
		}
	}
	if on("show_date") {
		s.dateLayout = goDate(or("date_format", "YYYY/MM/DD"))
	}
	if on("show_image_date") {
		s.imgDateLayout = goDate(or("image_date_format", "YYYY-MM-DD"))
	}
	for _, a := range list["albums"] {
		if uuid.MatchString(a) {
			s.albums = append(s.albums, a)
		} else {
			s.ignored = append(s.ignored, "albums: "+a)
		}
	}
	for _, k := range []string{"people", "excluded_people", "excluded_albums", "dates", "tags", "excluded_tags", "excluded_partners"} {
		if len(list[k]) > 0 {
			s.ignored = append(s.ignored, k)
		}
	}
	for _, k := range []string{"memories", "show_videos", "live_photos"} {
		if on(k) {
			s.ignored = append(s.ignored, k)
		}
	}
	if len(s.albums) == 0 {
		return s, errors.New("frame mode needs at least one album ID under `albums:`")
	}
	return s, nil
}

// readEnv reads immich-kiosk's systemd EnvironmentFile. Reading it here keeps
// the API key out of the player's environment and command line.
func readEnv(path string) (url, key string, err error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return "", "", err
	}
	for l := range strings.Lines(string(b)) {
		k, v, _ := strings.Cut(strings.TrimSpace(l), "=")
		if len(v) > 1 && (v[0] == '"' || v[0] == '\'') && v[len(v)-1] == v[0] {
			v = v[1 : len(v)-1]
		}
		switch k {
		case "KIOSK_IMMICH_URL":
			url = strings.TrimRight(v, "/")
		case "KIOSK_IMMICH_API_KEY":
			key = v
		}
	}
	if url == "" || key == "" {
		return "", "", fmt.Errorf("%s must set KIOSK_IMMICH_URL and KIOSK_IMMICH_API_KEY", path)
	}
	return url, key, nil
}

func (s settings) hides(country string) bool {
	return slices.ContainsFunc(s.hideCountries, func(h string) bool { return strings.EqualFold(h, country) })
}
