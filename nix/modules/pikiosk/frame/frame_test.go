package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"image"
	"image/color"
	"image/jpeg"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const album = "0b1c2d3e-0000-4000-8000-000000000001"

func write(t *testing.T, text string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "f")
	if err := os.WriteFile(p, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

// The template in config/ is full of placeholder IDs; none may count as real.
func TestTemplateHasNoUsableAlbums(t *testing.T) {
	s, err := readSettings("../config/immich-kiosk.yaml")
	if err == nil {
		t.Fatal("want an error: the template has no real album")
	}
	if len(s.albums) != 0 || len(s.ignored) != 0 {
		t.Errorf("placeholders taken as real: albums %q, ignored %q", s.albums, s.ignored)
	}
}

func TestReadSettings(t *testing.T) {
	s, err := readSettings(write(t, `show_time: true
time_format: 12 # 12 or 24
show_date: true
date_format: YYYY/MM/DD
duration: 90 # seconds
layout: splitview
show_image_date: true
image_date_format: D MMM YYYY
albums:
  - "`+album+`"
  - favorites
people:
  - "0b1c2d3e-0000-4000-8000-000000000002"
tags:
  - "TAG_VALUE"
hide_countries:
  - "United States of America"
kiosk:
  port: 3000
`))
	if err != nil {
		t.Fatal(err)
	}
	if s.timeLayout != "3:04 PM" || s.dateLayout != "2006/01/02" || s.imgDateLayout != "2 Jan 2006" {
		t.Errorf("layouts %q %q %q", s.timeLayout, s.dateLayout, s.imgDateLayout)
	}
	if s.every != 2*time.Minute || !s.split || !s.hides("united states of america") {
		t.Errorf("every %v, split %v, hide %q", s.every, s.split, s.hideCountries)
	}
	if !slices.Equal(s.albums, []string{album}) || !slices.Equal(s.ignored, []string{"albums: favorites", "people"}) {
		t.Errorf("albums %q, ignored %q", s.albums, s.ignored)
	}
}

func TestReadEnv(t *testing.T) {
	u, k, err := readEnv(write(t, "# comment\nKIOSK_IMMICH_API_KEY='a=b$c'\nKIOSK_IMMICH_URL=https://photos.example/\n"))
	if err != nil || u != "https://photos.example" || k != "a=b$c" {
		t.Errorf("got %q %q %v", u, k, err)
	}
	if _, _, err := readEnv(write(t, "KIOSK_IMMICH_URL=https://photos.example\n")); err == nil {
		t.Error("want an error without a key")
	}
}

func picture(w, h int, c color.Color) []byte {
	m := image.NewRGBA(image.Rect(0, 0, w, h))
	for i := range w * h {
		m.Set(i%w, i/w, c)
	}
	var b bytes.Buffer
	if err := jpeg.Encode(&b, m, nil); err != nil {
		panic(err)
	}
	return b.Bytes()
}

// fakeImmich serves portraits: red ones, except that broken lists IDs whose
// preview is not a picture.
func fakeImmich(t *testing.T, broken ...string) *immich {
	n := 0
	mux := http.NewServeMux()
	mux.HandleFunc("GET /api/albums/{id}", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, `{"albumName":"Trip","assetCount":3}`)
	})
	mux.HandleFunc("POST /api/search/random", func(w http.ResponseWriter, r *http.Request) {
		var q struct{ AlbumIDs []string }
		if json.NewDecoder(r.Body).Decode(&q); !slices.Equal(q.AlbumIDs, []string{album}) {
			t.Errorf("album filter %q", q.AlbumIDs)
		}
		n++
		// Orientation 6 makes this landscape-shaped file a portrait.
		fmt.Fprintf(w, `[{"id":"p%d","localDateTime":"2024-07-04T10:00:00.000Z","exifInfo":{"exifImageWidth":400,"exifImageHeight":300,"orientation":"6","city":"Oslo","country":"Norway"}},
			{"id":"old","isArchived":true,"exifInfo":null},{"id":"gone","isTrashed":true,"exifInfo":null}]`, n)
	})
	mux.HandleFunc("GET /api/assets/{id}/thumbnail", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("x-api-key") != "k" {
			t.Error("missing API key")
		}
		if slices.Contains(broken, r.PathValue("id")) {
			fmt.Fprint(w, "not a picture")
			return
		}
		w.Write(picture(300, 400, color.RGBA{200, 0, 0, 255}))
	})
	srv := httptest.NewServer(mux)
	t.Cleanup(srv.Close)
	return &immich{base: srv.URL, key: "k", albums: []string{album}, client: *srv.Client()}
}

func newTestPainter(t *testing.T, s settings) (*painter, *image.RGBA) {
	t.Helper()
	p, err := newPainter(s, 600)
	if err != nil {
		t.Fatal(err)
	}
	return p, image.NewRGBA(image.Rect(0, 0, 1024, 600))
}

func red(c color.RGBA) bool { return c.R > 150 && c.G < 40 && c.B < 40 }

func TestPhotoPairsPortraitsAndSkipsBadOnes(t *testing.T) {
	im := fakeImmich(t, "p1", "p3")
	p, dst := newTestPainter(t, settings{split: true, imgAlbum: true, imgPlace: true})
	if err := p.photo(dst, im); err != nil {
		t.Fatal(err)
	}
	if l, r := dst.RGBAAt(256, 100), dst.RGBAAt(768, 100); !red(l) || !red(r) {
		t.Errorf("left %v, right %v, want both red", l, r)
	}
	for _, a := range im.queue {
		if a.ID == "old" || a.ID == "gone" {
			t.Errorf("queued %s", a.ID)
		}
	}
}

func TestPhotoReportsImmichDown(t *testing.T) {
	im := fakeImmich(t)
	im.base = "http://127.0.0.1:1"
	p, dst := newTestPainter(t, settings{})
	if err := p.photo(dst, im); err == nil {
		t.Error("want an error")
	}
}

func TestCoverCropsToTheCentre(t *testing.T) {
	src := image.NewGray(image.Rect(0, 0, 400, 100)) // black, white middle third
	for i := range src.Pix {
		if x := i % 400; x >= 133 && x < 267 {
			src.Pix[i] = 255
		}
	}
	dst := image.NewRGBA(image.Rect(0, 0, 50, 50))
	if err := cover(dst, dst.Rect, src); err != nil {
		t.Fatal(err)
	}
	for _, x := range []int{0, 25, 49} {
		if c := dst.RGBAAt(x, 25); c.R != 255 {
			t.Errorf("x=%d: %v, want white", x, c)
		}
	}
}

func TestClockLeavesThePhotoUntouched(t *testing.T) {
	p, c := newTestPainter(t, settings{timeLayout: "3:04 PM", dateLayout: "2006/01/02"})
	for i := range c.Pix {
		c.Pix[i] = 90
	}
	before, drawn := slices.Clone(c.Pix), false
	p.withClock(c, time.Now(), func(m *image.RGBA) { drawn = !bytes.Equal(m.Pix, before) })
	if !drawn {
		t.Error("no clock was drawn")
	}
	if !bytes.Equal(c.Pix, before) {
		t.Error("the photo was not restored")
	}
}

// With Immich down the screen must still be redrawn, so the clock stays right.
func TestRunKeepsTheClockGoing(t *testing.T) {
	if testing.Short() {
		t.Skip("waits for the next minute")
	}
	im := fakeImmich(t)
	im.base = "http://127.0.0.1:1"
	p, _ := newTestPainter(t, settings{every: time.Minute, timeLayout: "15:04"})
	frames := make(chan bool, 8)
	go run(p, im, image.Rect(0, 0, 1024, 600), func(m *image.RGBA) {
		frames <- slices.ContainsFunc(m.Pix, func(b byte) bool { return b > 200 && b < 255 }) || strings.Contains(string(m.Pix), "\xff\xff\xff\xff")
	})
	select {
	case text := <-frames:
		if !text {
			t.Error("frame has no clock on it")
		}
	case <-time.After(65 * time.Second):
		t.Error("nothing drawn within a minute")
	}
}

// deadConn swallows everything once dead is set, like a route that went away.
type deadConn struct {
	net.Conn
	dead *atomic.Bool
}

func (c deadConn) Write(b []byte) (int, error) {
	if c.dead.Load() {
		return len(b), nil
	}
	return c.Conn.Write(b)
}

func TestRecoversFromDeadConnection(t *testing.T) {
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {}))
	srv.EnableHTTP2 = true
	srv.StartTLS()
	defer srv.Close()

	tr := newTransport(100 * time.Millisecond)
	tr.TLSClientConfig = srv.Client().Transport.(*http.Transport).TLSClientConfig.Clone()
	var first *atomic.Bool
	tr.DialContext = func(ctx context.Context, network, addr string) (net.Conn, error) {
		c, err := new(net.Dialer).DialContext(ctx, network, addr)
		dead := new(atomic.Bool)
		if first == nil {
			first = dead
		}
		return deadConn{c, dead}, err
	}
	im := &immich{base: srv.URL, client: http.Client{Transport: tr, Timeout: time.Second}}
	if _, err := im.call("GET", "/", nil); err != nil {
		t.Fatal(err)
	}
	first.Store(true)
	im.call("GET", "/", nil) // may fail, but must not leave the dead connection in use
	if _, err := im.call("GET", "/", nil); err != nil {
		t.Fatalf("still stuck on the dead connection: %v", err)
	}
}
