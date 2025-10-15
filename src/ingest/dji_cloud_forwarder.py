import os
import json
from datetime import datetime, timezone
from dotenv import load_dotenv

# Optional deps: paho-mqtt for MQTT, websockets/httpx for WebSocket/REST
# pip install paho-mqtt httpx python-dotenv azure-eventhub
try:
    import paho.mqtt.client as mqtt
except Exception:
    mqtt = None

from src.common.eventhub_client import EHClient

"""
DJI Cloud API Forwarder

Subscribes to DJI Cloud telemetry topics (MQTT/Websocket depending on your setup),
normalizes payloads into the SkyGuard JSON schema, and forwards them to Azure Event Hubs.

Docs:
- DJI Cloud API Overview: https://developer.dji.com/cloud-api
- MQTT basics: https://developer.dji.com/doc/cloud-api-tutorial/en/overview/basic-concept/mqtt.html
"""

def normalize(payload: dict) -> dict:
    # Map DJI fields -> SkyGuard schema. Customize this mapping to your exact DJI topic schema.
    # Example assumes fields like:
    # payload = {"device_sn": "...", "workspace_id": "...", "position": {"lat":..,"lng":..,"alt":..}, "battery": 76, "status": "flying"}
    pos = payload.get("position", {})
    return {
        "droneId": payload.get("device_sn") or payload.get("drone_id"),
        "dockId": payload.get("dock_sn") or payload.get("dock_id"),
        "ts": datetime.now(timezone.utc).isoformat(),
        "lat": float(pos.get("lat")) if pos.get("lat") is not None else None,
        "lon": float(pos.get("lng")) if pos.get("lng") is not None else None,
        "alt": float(pos.get("alt")) if pos.get("alt") is not None else None,
        "battery": int(payload.get("battery", 0)),
        "status": payload.get("status", "unknown"),
        "speed": float(payload.get("speed", 0.0)),
    }

def start_mqtt_forwarder():
    load_dotenv()
    broker = os.getenv("DJI_MQTT_BROKER")
    username = os.getenv("DJI_MQTT_USERNAME")
    password = os.getenv("DJI_MQTT_PASSWORD")
    workspace = os.getenv("DJI_WORKSPACE_ID")

    eh_conn = os.getenv("EVENTHUB_CONNECTION_STRING")
    eh_name = os.getenv("EVENTHUB_NAME")
    if not (broker and username and password and workspace and eh_conn and eh_name):
        raise SystemExit("Set DJI_MQTT_* and EVENTHUB_* env vars")

    if mqtt is None:
        raise SystemExit("Install paho-mqtt: pip install paho-mqtt")

    client = EHClient(eh_conn, eh_name)

    def on_connect(client_mqtt, userdata, flags, rc):
        print("Connected to DJI MQTT with result code", rc)
        # Topic example - adjust per DJI docs / workspace
        topic = f"/sys/{workspace}/+/thing/event/+/post"
        client_mqtt.subscribe(topic, qos=1)
        print("Subscribed:", topic)

    def on_message(client_mqtt, userdata, msg):
        try:
            data = json.loads(msg.payload.decode("utf-8"))
            normalized = normalize(data)
            if normalized["droneId"]:
                client.send([normalized])
        except Exception as e:
            print("Failed to process message:", e)

    client_mqtt = mqtt.Client(client_id=username, clean_session=True, protocol=mqtt.MQTTv311)
    client_mqtt.username_pw_set(username=username, password=password)
    client_mqtt.on_connect = on_connect
    client_mqtt.on_message = on_message
    client_mqtt.connect(broker.replace("mqtts://", "").replace("mqtt://",""), 8883, 60)
    client_mqtt.loop_forever()

if __name__ == "__main__":
    start_mqtt_forwarder()
