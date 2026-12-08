package main

import (
	"context"
	"encoding/json"
	"fmt"
	"log"
	"math"
	"net/http"
	"net/url"
	"strconv"
	"strings"
)

// POST /elevation
//
// The app sends the planned route's path and gets back the total climb.
//
//	Request:  {"path": [{"lat": 40.7801, "lng": -73.9851}, ...]}
//	Response: {"gainFt": 224}
//
// Heights come from Open-Meteo's free elevation API (no key needed):
//
//	GET https://api.open-meteo.com/v1/elevation?latitude=40.78,40.79&longitude=-73.98,-73.97
//	→ {"elevation": [9.5, 12.0]}   (meters, one per coordinate, max 100 coordinates per request)

const (
	openMeteoURL      = "https://api.open-meteo.com/v1/elevation"
	maxPerRequest     = 100 // Open-Meteo's limit on coordinates per request
	sampleEveryMeters = 30  // one height every 30 m is plenty for a running route
	feetPerMeter      = 3.28084
	climbThresholdFt  = 6 // ignore ups and downs smaller than this (noise in the data)
)

type LatLng struct {
	Lat float64 `json:"lat"`
	Lng float64 `json:"lng"`
}

type elevationRequest struct {
	Path []LatLng `json:"path"`
}

type elevationResponse struct {
	GainFt float64 `json:"gainFt"` // total climb
}

// What Open-Meteo sends back.
type openMeteoResponse struct {
	Elevation []float64 `json:"elevation"` // meters
}

// elevationHandler handles POST /elevation.
func elevationHandler(client *http.Client, baseURL string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		var req elevationRequest
		if err := readJSON(r, &req); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "bad request"})
			return
		}
		if len(req.Path) == 0 {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "path is empty"})
			return
		}
		for _, p := range req.Path {
			if math.Abs(p.Lat) > 90 || math.Abs(p.Lng) > 180 {
				writeJSON(w, http.StatusBadRequest, map[string]string{"error": "coordinate out of range"})
				return
			}
		}

		pts := samplePath(req.Path, sampleEveryMeters)
		meters, err := fetchElevations(r.Context(), client, baseURL, pts)
		if err != nil {
			log.Printf("elevation: %v", err)
			writeJSON(w, http.StatusBadGateway, map[string]string{"error": "elevation lookup failed"})
			return
		}

		feet := make([]float64, len(meters))
		for i, m := range meters {
			feet[i] = m * feetPerMeter
		}
		writeJSON(w, http.StatusOK, elevationResponse{GainFt: elevationGain(feet)})
	}
}

func samplePath(path []LatLng, everyMeters float64) []LatLng {
	n := len(path)
	if n == 0 {
		return nil
	}
	res := []LatLng{path[0]}
	for i := 1; i < n; i++ {
		if distanceMeters(res[len(res)-1], path[i]) >= everyMeters || i == n-1 {
			res = append(res, path[i])
		}
	}
	return res
}

func distanceMeters(a, b LatLng) float64 {
	const earthRadius = 6_371_000
	const rad = math.Pi / 180
	sinLat := math.Sin((b.Lat - a.Lat) * rad / 2)
	sinLng := math.Sin((b.Lng - a.Lng) * rad / 2)
	h := sinLat*sinLat + math.Cos(a.Lat*rad)*math.Cos(b.Lat*rad)*sinLng*sinLng
	return 2 * earthRadius * math.Asin(math.Sqrt(min(h, 1))) // rounding can push h just past 1
}

// fetchElevations returns one height in meters per point, in the same order, maxPerRequest at a time.
func fetchElevations(ctx context.Context, client *http.Client, baseURL string, pts []LatLng) ([]float64, error) {
	res := make([]float64, 0, len(pts))
	for start := 0; start < len(pts); start += maxPerRequest {
		end := min(start+maxPerRequest, len(pts))
		heights, err := fetchChunk(ctx, client, baseURL, pts[start:end])
		if err != nil {
			return nil, err
		}
		res = append(res, heights...)
	}
	return res, nil
}

// fetchChunk gets the heights for up to maxPerRequest points in one request.
func fetchChunk(ctx context.Context, client *http.Client, baseURL string, chunk []LatLng) ([]float64, error) {
	lats := make([]string, len(chunk))
	lngs := make([]string, len(chunk))
	for i, p := range chunk {
		lats[i] = strconv.FormatFloat(p.Lat, 'f', 5, 64)
		lngs[i] = strconv.FormatFloat(p.Lng, 'f', 5, 64)
	}
	values := url.Values{}
	values.Set("latitude", strings.Join(lats, ","))
	values.Set("longitude", strings.Join(lngs, ","))
	myURL := baseURL + "?" + values.Encode()

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, myURL, nil)
	if err != nil {
		return nil, fmt.Errorf("build request: %w", err)
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("open-meteo: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("open-meteo status %d", resp.StatusCode)
	}

	var data openMeteoResponse
	if err := json.NewDecoder(resp.Body).Decode(&data); err != nil {
		return nil, fmt.Errorf("decode open-meteo: %w", err)
	}
	if len(data.Elevation) != len(chunk) {
		return nil, fmt.Errorf("open-meteo sent %d heights for %d points", len(data.Elevation), len(chunk))
	}
	return data.Elevation, nil
}

func elevationGain(feet []float64) float64 {
	if len(feet) == 0 {
		return 0
	}
	low, gain := feet[0], 0.0
	for _, x := range feet {
		if x-low >= climbThresholdFt {
			gain += x - low
			low = x
		} else if x < low {
			low = x
		}
	}
	return gain
}
