import os
import time
import json
import math
import random
from datetime import datetime, timezone
from argparse import ArgumentParser
from dotenv import load_dotenv

import sys, os as _os
sys.path.append(_os.path.abspath(_os.path.join(_os.path.dirname(__file__), "..", "..")))


from src.common.eventhub_client import EHClient

def jitter(v, pct=0.02):
    return v * (1 + random.uniform(-pct, pct))

def make_path(lat, lon, meters=500):
    # Generate a simple square path (approx) around starting point
    # 1 deg lat ~ 111,111 m ; 1 deg lon ~ 111,111 * cos(lat)
    dlat = meters / 111_111.0
    dlon = meters / (111_111.0 * max(0.1, math.cos(math.radians(lat))))
    return [
        (lat, lon),
        (lat, lon + dlon),
        (lat + dlat, lon + dlon),
        (lat + dlat, lon),
        (lat, lon)
    ]

def interpolate(p1, p2, t):
    return (p1[0] + (p2[0]-p1[0])*t, p1[1] + (p2[1]-p1[1])*t)

def generate_stream(drone_id, dock_id, start_lat, start_lon, seconds, hz, geofence_breach=False):
    path = make_path(start_lat, start_lon, meters=600)
    leg = 0
    steps_per_leg = int(seconds * hz / (len(path)-1))
    battery = 100

    for i in range(int(seconds*hz)):
        t = (i % steps_per_leg) / max(1, steps_per_leg-1)
        p1 = path[leg]
        p2 = path[(leg+1) % len(path)]
        lat, lon = interpolate(p1, p2, t)

        if geofence_breach and i > int(0.3 * seconds * hz):
            # nudge into the sample geofence polygon in kusto/schema.kql
            lat = 12.942 + random.uniform(-0.0005, 0.0005)
            lon = 77.562 + random.uniform(-0.0005, 0.0005)

        status = "flying" if i % (10*hz) < (8*hz) else "docked"
        alt = 120.0 if status == "flying" else 0.5
        speed = 12.0 if status == "flying" else 0.0
        battery = max(0, battery - (0.02 if status == "flying" else 0.005))

        yield {
            "droneId": drone_id,
            "dockId": dock_id,
            "ts": datetime.now(timezone.utc).isoformat(),
            "lat": round(jitter(lat, 0.0005), 6),
            "lon": round(jitter(lon, 0.0005), 6),
            "alt": round(jitter(alt), 2),
            "battery": int(battery),
            "status": status,
            "speed": round(jitter(speed), 2)
        }

        if (i+1) % steps_per_leg == 0:
            leg = (leg + 1) % (len(path)-1)

        time.sleep(1.0 / hz)

def main():
    load_dotenv()
    parser = ArgumentParser()
    parser.add_argument("--seconds", type=int, default=60)
    parser.add_argument("--drones", type=int, default=int(os.getenv("DRONE_COUNT", "3")))
    parser.add_argument("--hz", type=float, default=float(os.getenv("MESSAGE_FREQUENCY_HZ", "1")))
    parser.add_argument("--geofence-breach", action="store_true")
    args = parser.parse_args()

    conn = os.getenv("EVENTHUB_CONNECTION_STRING")
    hub  = os.getenv("EVENTHUB_NAME")
    if not conn or not hub:
        raise SystemExit("Please set EVENTHUB_CONNECTION_STRING and EVENTHUB_NAME in .env")

    client = EHClient(conn, hub)

    base_lat, base_lon = 12.941, 77.561  # near sample polygon
    try:
        for d in range(args.drones):
            drone_id = f"DR-{d+1:03d}"
            dock_id  = f"DK-{(d%2)+1:02d}"
            # staggered start
            stream = generate_stream(drone_id, dock_id, base_lat+0.01*d, base_lon+0.01*d,
                                     seconds=args.seconds, hz=args.hz,
                                     geofence_breach=(args.geofence_breach and d == 0))
            # send in background-like loop interleaving
            for payload in stream:
                client.send([payload])
    finally:
        client.close()

if __name__ == "__main__":
    main()
