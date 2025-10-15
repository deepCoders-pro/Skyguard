import os
from typing import Iterable, Union, Dict, Any
import json
from datetime import datetime
from azure.eventhub import EventHubProducerClient, EventData

class EHClient:
    def __init__(self, connection_str: str, eventhub_name: str):
        self.producer = EventHubProducerClient.from_connection_string(
            conn_str=connection_str, eventhub_name=eventhub_name
        )

    def send(self, records: Iterable[Union[Dict[str, Any], str]]):
        # records can be dicts (JSON) or raw strings
        event_data_batch = self.producer.create_batch()
        for rec in records:
            payload = json.dumps(rec) if isinstance(rec, dict) else str(rec)
            ed = EventData(payload)
            try:
                event_data_batch.add(ed)
            except ValueError:
                # batch full - send and start a new one
                self.producer.send_batch(event_data_batch)
                event_data_batch = self.producer.create_batch()
                event_data_batch.add(ed)
        if len(event_data_batch) > 0:
            self.producer.send_batch(event_data_batch)

    def close(self):
        self.producer.close()
