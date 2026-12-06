// Copyright Contributors to Agones a Series of LF Projects, LLC.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

package main

import (
	"context"
	"net"
	"slices"
	"time"

	"github.com/sirupsen/logrus"
)

// addressPollInterval is how often the SDK server checks whether its pod's addresses changed.
const addressPollInterval = 250 * time.Millisecond

// watchPodAddresses calls onMove whenever the pod's non-loopback addresses change, which is what
// happens when a VM-based runtime (Kata) live-migrates the pod: the process keeps running, but
// connections from the old address get no replies and nothing resets them. (Kata adds the new
// address and leaves the old one in place, so any change counts, not only a removal.)
func watchPodAddresses(ctx context.Context, logger *logrus.Entry, onMove func()) {
	last, err := podAddresses()
	if err != nil {
		logger.WithError(err).Warn("Could not read the pod's addresses: not watching for a migration")
		return
	}
	ticker := time.NewTicker(addressPollInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
		current, err := podAddresses()
		if err != nil || len(current) == 0 {
			continue
		}
		if !slices.Equal(last, current) {
			logger.WithField("old", last).WithField("new", current).Info("Pod addresses changed: closing connections to the API server")
			onMove()
			last = current
		}
	}
}

func podAddresses() ([]string, error) {
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		return nil, err
	}
	var result []string
	for _, a := range addrs {
		if ipn, ok := a.(*net.IPNet); ok && !ipn.IP.IsLoopback() && !ipn.IP.IsLinkLocalUnicast() {
			result = append(result, ipn.IP.String())
		}
	}
	slices.Sort(result)
	return result, nil
}
