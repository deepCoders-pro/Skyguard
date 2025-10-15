let
    Cluster = "https://<cluster>.<region>.kusto.windows.net",
    Database = "skyguarddb",
    Source = Kusto.Contents(Cluster),
    DB = Source{[Name=Database]}[Data],
    DroneTelemetry = DB{[Name="DroneTelemetry"]}[Data],
    LastKnown = DB{[Name="LastKnown"]}[Data]
in
    LastKnown
