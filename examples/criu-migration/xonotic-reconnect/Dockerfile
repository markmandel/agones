# Copyright Contributors to Agones a Series of LF Projects, LLC.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# The Xonotic example with a wrapper that reconnects to the SDK sidecar when a health ping fails
# (main.go is examples/xonotic/main.go plus that change), for the CRIU migration spike.
FROM golang:1.26.11 AS builder
WORKDIR /go/src/xonotic
COPY go.mod go.sum main.go ./
RUN go build -o wrapper .

FROM us-docker.pkg.dev/agones-images/examples/xonotic-example:2.8
COPY --from=builder --chown=xonotic:xonotic /go/src/xonotic/wrapper /home/xonotic/wrapper
