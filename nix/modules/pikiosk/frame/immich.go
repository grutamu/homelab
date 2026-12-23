package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	_ "image/jpeg"
	"io"
	"math/rand/v2"
	"net/http"
	"strings"
	"time"

	_ "golang.org/x/image/webp"
)

type asset struct {
	ID         string    `json:"id"`
	When       time.Time `json:"localDateTime"`
	IsArchived bool      `json:"isArchived"`
	IsTrashed  bool      `json:"isTrashed"`
	Visibility string    `json:"visibility"`
	Exif       struct {
		W           int    `json:"exifImageWidth"`
		H           int    `json:"exifImageHeight"`
		Orientation string `json:"orientation"`
		City        string `json:"city"`
		State       string `json:"state"`
		Country     string `json:"country"`
	} `json:"exifInfo"`
	album string
}

func (a asset) portrait() bool {
	w, h := a.Exif.W, a.Exif.H
	if len(a.Exif.Orientation) == 1 && strings.Contains("5678", a.Exif.Orientation) {
		w, h = h, w // EXIF orientations 5-8 are rotated by 90 degrees
	}
	return h > w
}

// badPhoto marks a photo that can't be drawn, as opposed to Immich being
// unreachable: skip it rather than retry it.
type badPhoto struct{ error }

type immich struct {
	base, key string
	client    http.Client
	albums    []string
	archived  bool
	queue     []asset
}

// newTransport notices a connection that died without closing, which happens at
// every boot when Tailscale takes over the route to Immich. Without the pings,
// HTTP/2 sends each retry down the dead connection until TCP gives up, many
// minutes later.
func newTransport(ping time.Duration) *http.Transport {
	t := http.DefaultTransport.(*http.Transport).Clone()
	t.HTTP2 = &http.HTTP2Config{SendPingTimeout: ping, PingTimeout: ping}
	return t
}

func (im *immich) call(method, path string, body any) ([]byte, error) {
	var r io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return nil, err
		}
		r = bytes.NewReader(b)
	}
	req, err := http.NewRequest(method, im.base+path, r)
	if err != nil {
		return nil, err
	}
	req.Header.Set("x-api-key", im.key)
	req.Header.Set("Content-Type", "application/json")
	resp, err := im.client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 300 {
		return nil, fmt.Errorf("%s %s: HTTP %d", method, req.URL.Path, resp.StatusCode)
	}
	const limit = 16 << 20
	b, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err == nil && len(b) > limit {
		err = fmt.Errorf("%s: response over %d MB", req.URL.Path, limit>>20)
	}
	return b, err
}

// refill queues random photos, choosing albums in proportion to their size
// like immich-kiosk's asset_weighting.
func (im *immich) refill() error {
	type album struct {
		Name  string `json:"albumName"`
		Count int    `json:"assetCount"`
	}
	albums, total := make([]album, len(im.albums)), 0
	for i, id := range im.albums {
		b, err := im.call("GET", "/api/albums/"+id+"?withoutAssets=true", nil)
		if err == nil {
			err = json.Unmarshal(b, &albums[i])
		}
		if err != nil {
			return err
		}
		total += albums[i].Count
	}
	if total == 0 {
		return errors.New("the configured albums are empty")
	}
	for range 4 { // several small draws, so albums stay mixed
		i, n := 0, rand.IntN(total)
		for n >= albums[i].Count {
			n -= albums[i].Count
			i++
		}
		b, err := im.call("POST", "/api/search/random", map[string]any{
			"albumIds": []string{im.albums[i]}, "size": 10, "type": "IMAGE", "withExif": true,
		})
		if err != nil {
			return err
		}
		var got []asset
		if err := json.Unmarshal(b, &got); err != nil {
			return err
		}
		for _, a := range got {
			if a.IsTrashed || !im.archived && (a.IsArchived || a.Visibility == "archive") {
				continue
			}
			a.album = albums[i].Name
			im.queue = append(im.queue, a)
		}
	}
	rand.Shuffle(len(im.queue), func(a, b int) { im.queue[a], im.queue[b] = im.queue[b], im.queue[a] })
	return nil
}

func (im *immich) next(portraitOnly bool) (asset, error) {
	for try := range 2 {
		for i, a := range im.queue {
			if !portraitOnly || a.portrait() {
				im.queue = append(im.queue[:i], im.queue[i+1:]...)
				return a, nil
			}
		}
		if try == 0 {
			if err := im.refill(); err != nil {
				return asset{}, err
			}
		}
	}
	return asset{}, errors.New("no matching photo in the configured albums")
}

// picture fetches the preview Immich already generated (1440 px by default),
// so nothing on the Pi ever touches an original.
func (im *immich) picture(a asset) (image.Image, error) {
	b, err := im.call("GET", "/api/assets/"+a.ID+"/thumbnail?size=preview&edited=true", nil)
	if err != nil {
		return nil, err
	}
	c, _, err := image.DecodeConfig(bytes.NewReader(b))
	if err != nil {
		return nil, badPhoto{err}
	}
	if c.Width*c.Height > 12_000_000 {
		return nil, badPhoto{fmt.Errorf("preview is %dx%d, too big to decode here", c.Width, c.Height)}
	}
	m, _, err := image.Decode(bytes.NewReader(b))
	if err != nil {
		return nil, badPhoto{err}
	}
	return m, nil
}
