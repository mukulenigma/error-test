#!/bin/bash

config_file="/data/wg-dashboard.ini"

trap 'stop_service' SIGTERM

# Hash password with bcrypt
hash_password() {
  python3 -c "import bcrypt; print(bcrypt.hashpw('$1'.encode(), bcrypt.gensalt(12)).decode())"
}

# Function to set or update section/key/value in the INI file
set_ini() {
  local section="$1" key="$2" value="$3"
  local current_value
  
  # Add section if it doesn't exist
  grep -q "^\[${section}\]" "$config_file" \
    || printf "\n[%s]\n" "${section}" >> "$config_file"
  
  # Check current value if key exists
  if grep -q "^[[:space:]]*${key}[[:space:]]*=" "$config_file"; then
    current_value=$(grep "^[[:space:]]*${key}[[:space:]]*=" "$config_file" | cut -d= -f2- | xargs)
    
    # Don't display actual value if it's a password field
    if [[ "$key" == *"password"* ]]; then
      if [ "$current_value" = "$value" ]; then
        echo "- $key is already set correctly (value hidden)"
        return 0
      fi
      sed -i "/^\[${section}\]/,/^\[/{s|^[[:space:]]*${key}[[:space:]]*=.*|${key} = ${value}|}" "$config_file"
      echo "- Updated $key (value hidden)"
    else
      if [ "$current_value" = "$value" ]; then
        echo "- $key is already set correctly ($value)"
        return 0
      fi
      sed -i "/^\[${section}\]/,/^\[/{s|^[[:space:]]*${key}[[:space:]]*=.*|${key} = ${value}|}" "$config_file"
      echo "- Updated $key to: $value"
    fi
  else
    sed -i "/^\[${section}\]/a ${key} = ${value}" "$config_file"
    
    # Don't display actual value if it's a password field
    if [[ "$key" == *"password"* ]]; then
      echo "- Added new setting $key (value hidden)"
    else
      echo "- Added new setting $key: $value"
    fi
  fi
}

stop_service() {
  echo "[WGDashboard] Stopping WGDashboard..."
  /bin/bash ./wgd.sh stop
  exit 0
}

echo "------------------------- START ----------------------------"
echo "Starting the WGDashboard Docker container."

ensure_installation() {
  echo "Quick-installing..."
  
  # Make the wgd.sh script executable.
  chmod +x "${WGDASH}"/src/wgd.sh
  cd "${WGDASH}"/src || exit
  
  # Github issue: https://github.com/donaldzou/WGDashboard/issues/723
  echo "Checking for stale pids..."
  if [[ -f ${WGDASH}/src/gunicorn.pid ]]; then
    echo "Found stale pid, removing..."
    rm ${WGDASH}/src/gunicorn.pid
  fi
  
  # Removing clear shell command from the wgd.sh script to enhance docker logging.
  echo "Removing clear command from wgd.sh for better Docker logging."
  sed -i '/clear/d' ./wgd.sh
  
  # Create required directories and links
  if [ ! -d "/data/db" ]; then
    echo "Creating database dir"
    mkdir -p /data/db
  fi
  
  if [ ! -d "${WGDASH}/src/db" ]; then
    ln -s /data/db "${WGDASH}/src/db"
  fi
  
  if [ ! -f "${config_file}" ]; then
    echo "Creating wg-dashboard.ini file"
    touch "${config_file}"
  fi
  
  if [ ! -f "${WGDASH}/src/wg-dashboard.ini" ]; then
    ln -s "${config_file}" "${WGDASH}/src/wg-dashboard.ini"
  fi

  # Create the Python virtual environment.
  . "${WGDASH}/src/venv/bin/activate"
  
  # Use the bash interpreter to install WGDashboard according to the wgd.sh script.
  /bin/bash ./wgd.sh install
  
  echo "Looks like the installation succeeded. Moving on."
  
  # Setup WireGuard if needed
  if [ ! -f "/etc/wireguard/enigma.conf" ]; then
    cp -a "/configs/enigma.conf.template" "/etc/wireguard/enigma.conf"
    
    echo "Setting a secure private key."
    local privateKey
    privateKey=$(wg genkey)
    sed -i "s|^PrivateKey *=.*$|PrivateKey = ${privateKey}|g" /etc/wireguard/enigma.conf
    
    echo "Done setting template."
  else
    echo "Existing enigma configuration file found, using that."
  fi
}

set_envvars() {
  printf "\n------------- SETTING ENVIRONMENT VARIABLES ----------------\n"
  
  # Check if config file is empty
  if [ ! -s "${config_file}" ]; then
    echo "Config file is empty. Creating initial structure."
  fi
  
  echo "Checking basic configuration:"
  set_ini Peers peer_global_dns "${global_dns}"
  
  if [ -z "${public_ip}" ]; then
    public_ip=$(curl -s ifconfig.me)
    echo "Automatically detected public IP: ${public_ip}" 
  fi
  
  set_ini Peers remote_endpoint "${public_ip}"
  set_ini Server app_port "${wgd_port}"
  set_ini Server dashboard_api_key "true"  
  # Account settings - process all parameters
  [[ -n "$username" ]] && echo "Configuring user account:"
  # Basic account variables
  [[ -n "$username" ]] && set_ini Account username "${username}"
  
  if [[ -n "$password" ]]; then
    echo "- Setting password"
    set_ini Account password "$(hash_password "${password}")"
  fi
  
  # Additional account variables
  [[ -n "$enable_totp" ]] && set_ini Account enable_totp "${enable_totp}"
  [[ -n "$totp_verified" ]] && set_ini Account totp_verified "${totp_verified}"
  [[ -n "$totp_key" ]] && set_ini Account totp_key "${totp_key}"
  
  # Welcome session
  [[ -n "$welcome_session" ]] && set_ini Other welcome_session "${welcome_session}"
  # If username and password are set but welcome_session isn't, disable it
  if [[ -n "$username" && -n "$password" && -z "$welcome_session" ]]; then
    set_ini Other welcome_session "false"
  fi
  
  # Autostart WireGuard
  if [[ -n "$wg_autostart" ]]; then
    echo "Configuring WireGuard autostart:"
    set_ini WireGuardConfiguration autostart "${wg_autostart}"
  fi
  
  # Email (check if any settings need to be configured)
  email_vars=("email_server" "email_port" "email_encryption" "email_username" "email_password" "email_from" "email_template")
  for var in "${email_vars[@]}"; do
    if [ -n "${!var}" ]; then
      echo "Configuring email settings:"
      break
    fi
  done
  
  # Email (iterate through all possible fields)
  email_fields=("server:email_server" "port:email_port" "encryption:email_encryption" 
                "username:email_username" "email_password:email_password" 
                "send_from:email_from" "email_template:email_template")
  
  for field_pair in "${email_fields[@]}"; do
    IFS=: read -r field var <<< "$field_pair"
    [[ -n "${!var}" ]] && set_ini Email "$field" "${!var}"
  done
}
# ---------- END REPLACEMENT ----------
generate_api_key() {
  echo "------------- GENERATING WGDashboard API KEY ----------------"

  local DB_PATH="${WGDASH}/src/db/wgdashboard.db"

  if ! command -v sqlite3 >/dev/null 2>&1; then
    apk add --no-cache sqlite >/dev/null 2>&1 || {
      echo "sqlite3 not available; skipping."; return
    }
  fi

  grep -q "^\[Server\]" "$config_file" || echo "[Server]" >> "$config_file"
  if grep -q "^dashboard_api_key" "$config_file"; then
    sed -i "s/^dashboard_api_key.*/dashboard_api_key = true/" "$config_file"
  else
    awk '/^\[Server\]/{print;print "dashboard_api_key = true";next}1' "$config_file" > /tmp/.ini && mv /tmp/.ini "$config_file"
  fi

  for i in {1..30}; do
    if [ -f "$DB_PATH" ] && sqlite3 "$DB_PATH" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='DashboardAPIKeys';" | grep -q 1; then
      break
    fi
    sleep 1
  done
  if [ ! -f "$DB_PATH" ]; then
    echo "⚠️ DB not found at $DB_PATH; skipping API key generation."; return
  fi
  if ! sqlite3 "$DB_PATH" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='DashboardAPIKeys';" | grep -q 1; then
    echo "⚠️ Table DashboardAPIKeys not ready yet; skipping."; return
  fi
  echo "Using DB: $DB_PATH"

  local existing_key expired_key api_key
  existing_key=$(sqlite3 "$DB_PATH" 'SELECT "Key" FROM "DashboardAPIKeys" WHERE "ExpiredAt" IS NULL ORDER BY "CreatedAt" DESC LIMIT 1;')
  if [ -n "$existing_key" ]; then
    :
  else
    expired_key=$(sqlite3 "$DB_PATH" 'SELECT "Key" FROM "DashboardAPIKeys" WHERE "ExpiredAt" IS NOT NULL ORDER BY "CreatedAt" DESC LIMIT 1;')
    if [ -n "$expired_key" ]; then
      sqlite3 "$DB_PATH" "UPDATE \"DashboardAPIKeys\" SET \"ExpiredAt\"=NULL WHERE \"Key\"='$expired_key';"
    else
      api_key=$(python3 - <<'PY'
import secrets; print(secrets.token_hex(32))
PY
)
      sqlite3 "$DB_PATH" <<SQL
INSERT INTO "DashboardAPIKeys" ("Key","CreatedAt","ExpiredAt")
VALUES ('$api_key', CURRENT_TIMESTAMP, NULL);
SQL
    fi
  fi

  # always read back the key, strip CR/LF, and write to file cleanly
  local DB_KEY
  DB_KEY=$(sqlite3 "$DB_PATH" 'SELECT "Key" FROM "DashboardAPIKeys" WHERE "ExpiredAt" IS NULL ORDER BY "CreatedAt" DESC LIMIT 1;')
  echo -n "$DB_KEY" | tr -d '\r\n' > /data/api_key.txt
  chmod 600 /data/api_key.txt || true
  echo "✅ API key saved to /data/api_key.txt"

  ( cd "${WGDASH}/src" && /bin/bash ./wgd.sh restart ) || true

  local K
  K="$(tr -d '\r\n' </data/api_key.txt)"
  for i in {1..20}; do
    if curl -fsS "http://127.0.0.1:10086/api/handshake" -H "wg-dashboard-apikey: $K" >/dev/null 2>&1; then
      echo "[HANDSHAKE OK] key accepted by API."; return
    fi
    sleep 1
  done
  echo "[HANDSHAKE FAIL] API did not accept /data/api_key.txt"
  echo "[DEBUG] DB rows:"
  sqlite3 "$DB_PATH" 'SELECT length("Key"), "Key", "ExpiredAt" FROM "DashboardAPIKeys";' 2>/dev/null || true
  echo "[DEBUG] File bytes(hex): $(xxd -ps -c 256 /data/api_key.txt)"
}

# Start service and monitor logs
start_and_monitor() {
  printf "\n---------------------- STARTING CORE -----------------------\n"
  
  # Due to some instances complaining about this, making sure its there every time.
  mkdir -p /dev/net
  mknod /dev/net/tun c 10 200
  chmod 600 /dev/net/tun

  # Actually starting WGDashboard
  echo "Activating Python venv and executing the WireGuard Dashboard service."
  bash ./wgd.sh start
  
  # Wait a second before continuing, to give the python program some time to get ready.
  sleep 1
  generate_api_key
  echo -e "\nEnsuring container continuation."
    
  # Find and monitor log file
  local logdir="${WGDASH}/src/log"
  latestErrLog=$(find "$logdir" -name "error_*.log" -type f -print | sort -r | head -n 1)
  
  # Only tail the logs if they are found
  if [ -n "$latestErrLog" ]; then
    tail -f "$latestErrLog" &
    # Wait for the tail process to end.
    wait $!
  else
    echo "No log files found to tail. Something went wrong, exiting..."
    exit 1
  fi
}

# Main execution flow
ensure_installation
set_envvars
start_and_monitor
