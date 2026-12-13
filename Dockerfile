FROM ruby:2.7.8-alpine

MAINTAINER devops@standout.se

ENV USER=runner
ENV GROUP=runner
ENV UID=10000
ENV GID=10000

RUN apk --update add --no-cache git build-base && \
    rm -rf /var/lib/apt/lists/*

RUN addgroup -g $GID $GROUP && \
    adduser \
    --disabled-password \
    --gecos "" \
    --home "/home/$USER" \
    --no-create-home \
    --ingroup "$GROUP" \
    --uid "$UID" \
    "$USER" && \
    mkdir -p "/home/$USER"

COPY config/gemrc /etc/gemrc
COPY config/gemrc /usr/local/etc/gemrc

COPY src/ /home/runner/

RUN gem install \
  'activesupport:6.1.7.7' \
  'activesupport:7.1.3.3' \
  'base64:0.2.0' \
  'builder:3.2.4' \
  'crack:1.0.0' \
  'csv:3.3.0' \
  'date:3.3.4' \
  'down:5.4.2' \
  'groupdate:6.2.1' \
  'faraday-retry:2.2.1' \
  'faraday:2.8.1' \
  'json:2.7.2' \
  'money:6.19.0' \
  'nokogiri:1.15.6' \
  'httparty:0.22.0' \
  'pdf-reader:2.12.0' \
  'rexml:3.2.8' \
  'ruby-openai:7.3.1' \
  'roo:2.10.1' \
  'google-cloud-bigquery:1.51.1' \
  'moss_generator' \
  'pry-byebug' \
  --no-doc && \
  chmod 0755 /usr/local/bundle

# Step code runs as $USER; it must not own or be able to write anything it
# could use to replace code a later step runs.
RUN test "$(stat -c '%u:%g %a' /)" = "0:0 755" && \
    test -z "$(find / -xdev \
      \( -path /proc -o -path /sys -o -path /dev -o -path /tmp -o -path /var/tmp \) -prune -o \
      \( -user "$UID" -o -group "$GID" -o \( -perm -0002 ! -type l \) \) -print)"

USER $USER

ENV HOME=/tmp/app-tmp
ENV TMPDIR=/tmp/app-tmp
ENV GEM_HOME=/tmp/gem-home
ENV GEM_PATH=/tmp/gem-home:/usr/local/bundle:/usr/local/lib/ruby/gems/2.7.0
