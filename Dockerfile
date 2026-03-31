# SQLite Health Monitor for *arr Apps
FROM alpine:latest

# Install required tools
RUN apk add --no-cache \
    sqlite \
    bash \
    curl \
    ca-certificates \
    tzdata

# Copy the monitoring script
COPY health-check.sh /usr/local/bin/health-check.sh
RUN chmod +x /usr/local/bin/health-check.sh

# Set up working directory
WORKDIR /monitor

# Health check runs every 30 minutes (1800 seconds)
CMD ["sh", "-c", "while true; do /usr/local/bin/health-check.sh; sleep 1800; done"]
