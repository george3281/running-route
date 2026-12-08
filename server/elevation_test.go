package main

import (
	"context"
	"encoding/json"
	"math"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
)

func TestElevationMath(t *testing.T) {
	// One degree of latitude is about 111,195 m; so is one of longitude at the equator, half that at 60°N.
	for _, c := range []struct {
		a, b LatLng
		want float64
	}{
		{LatLng{40, -73}, LatLng{40, -73}, 0},
		{LatLng{40, -73}, LatLng{41, -73}, 111195},
		{LatLng{0, 0}, LatLng{0, 1}, 111195},
		{LatLng{60, 0}, LatLng{60, 1}, 55597},
	} {
		if got := distanceMeters(c.a, c.b); math.Abs(got-c.want) > 10 {
			t.Errorf("distanceMeters(%v, %v) = %v, want %v", c.a, c.b, got, c.want)
		}
	}

	for _, c := range []struct {
		feet []float64
		want float64
	}{
		{nil, 0},
		{[]float64{30, 32, 30, 32, 30}, 0},
		{[]float64{30, 33, 38, 32, 42}, 18},
		{[]float64{0, 6}, 6},
	} {
		if got := elevationGain(c.feet); got != c.want {
			t.Errorf("elevationGain(%v) = %v, want %v", c.feet, got, c.want)
		}
	}

	// Points about 12 m apart: keep the first, the one at 36 m, and the last.
	var path []LatLng
	for i := 0; i < 6; i++ {
		path = append(path, LatLng{Lat: float64(i) * 12 / 111195})
	}
	got := samplePath(path, 30)
	if len(got) != 3 || got[0] != path[0] || got[1] != path[3] || got[2] != path[5] {
		t.Errorf("samplePath = %v", got)
	}
	if samplePath(nil, 30) != nil {
		t.Error("samplePath(nil) should be nil")
	}
}

func TestFetchElevations(t *testing.T) {
	requests := 0
	fake := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests++
		lats := strings.Split(r.URL.Query().Get("latitude"), ",")
		heights := make([]float64, len(lats))
		for i, lat := range lats {
			heights[i], _ = strconv.ParseFloat(lat, 64) // echo the latitude back, so order can be checked
		}
		json.NewEncoder(w).Encode(openMeteoResponse{Elevation: heights})
	}))
	defer fake.Close()

	for _, c := range []struct{ points, requests int }{{0, 0}, {1, 1}, {100, 1}, {101, 2}, {250, 3}} {
		requests = 0
		pts := make([]LatLng, c.points)
		for i := range pts {
			pts[i] = LatLng{Lat: float64(i)}
		}
		got, err := fetchElevations(context.Background(), fake.Client(), fake.URL, pts)
		if err != nil || len(got) != c.points || requests != c.requests {
			t.Fatalf("%d points: %d heights, %d requests, err %v", c.points, len(got), requests, err)
		}
		for i, h := range got {
			if h != float64(i) {
				t.Fatalf("%d points: height %d is %v, out of order", c.points, i, h)
			}
		}
	}

	broken := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusInternalServerError)
	}))
	defer broken.Close()
	if _, err := fetchElevations(context.Background(), broken.Client(), broken.URL, []LatLng{{}}); err == nil {
		t.Fatal("want an error when Open-Meteo returns 500")
	}
}
