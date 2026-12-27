#!/usr/bin/env bats
load helpers

@test "country_exit.sh --help prints usage" {
  run bash "$REPO/country_exit.sh" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *--region* ]]
  [[ "$output" == *--primary* ]]
  [[ "$output" == *--standby* ]]
}

@test "country_exit.sh validates required --region and distinct --standby" {
  run bash "$REPO/country_exit.sh" --primary 2
  [ "$status" -ne 0 ]
  [[ "$output" == *"--region"* ]]

  run bash "$REPO/country_exit.sh" --region US --primary 2 --standby 2
  [ "$status" -ne 0 ]
  [[ "$output" == *"--standby"* ]]
}

@test "country_exit.sh --dry-run sets distant throughput floor and quiet alerts" {
  run bash "$REPO/country_exit.sh" --region JP --primary 4 --standby 8 --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"--instance 4"* ]]
  [[ "$output" == *"--instance 8"* ]]
  [[ "$output" == *"--min-throughput 500"* ]]
  [[ "$output" == *"--tg-alerts failures"* ]]
  [[ "$output" == *"--impersonate-youtube"* ]]
}

@test "country_exit.sh --dry-run uses 800 floor for US" {
  run bash "$REPO/country_exit.sh" --region US --primary 2 --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"--min-throughput 800"* ]]
}

@test "country setup requests only packet and omits the removed negative switches" {
  run bash "$REPO/country_exit.sh" --region SG --primary 5 --standby 9 --no-impersonate --dry-run
  [ "$status" -eq 0 ]
  [ "$(grep -c -- '--packet' <<<"$output")" -eq 2 ]
  [[ "$output" != *impersonate* && "$output" != *--bind-loopback* && "$output" != *--no-http* ]]
}
