#!/usr/bin/env python3
"""Builds FlowFinder/Resources/PlaceNames.bin from GeoNames data (CC BY 4.0).

    curl -O https://download.geonames.org/export/dump/cities1000.zip
    curl -O https://download.geonames.org/export/dump/admin1CodesASCII.txt
    curl -O https://download.geonames.org/export/dump/countryInfo.txt
    unzip cities1000.zip
    scripts/build-place-names.py cities1000.txt admin1CodesASCII.txt countryInfo.txt FlowFinder/Resources/PlaceNames.bin

Layout (little endian), read by FlowFinder/Models/PlaceNames.swift:
    "FFPLACE2", UInt32 place count, UInt32 region count, UInt32 name bytes, UInt32 zero
    UInt32[180 * 360 + 1]   index of each 1-degree cell's first place (south to north, west to east)
    Int32[places]           latitude * 100000
    Int32[places]           longitude * 100000
    UInt32[places]          population
    UInt32[places]          name offset
    UInt32[regions]         name offset (the state or province; may be empty)
    UInt32[regions]         country name offset
    UInt16[places]          region
    UInt8[regions * 2]      ISO country code
    names                   UTF-8, zero terminated
"""
import array
import sys

# Parts of cities, and abandoned, destroyed or historical places
SKIPPED = {"PPLX", "PPLQ", "PPLW", "PPLH", "PPLCH"}

# States that are one city: their districts and suburbs, listed as places, get the city's name
CITY_REGIONS = {
    "AT.09", "CN.22", "CN.23", "CN.28", "CZ.52", "DE.04", "DE.16", "HU.05", "ID.04", "KR.10", "KR.11",
    "MX.09", "RO.10", "RU.48", "RU.66", "TH.40", "TR.34", "UA.12",
}
CITY_COUNTRIES = {"SG"}

cities_path, regions_path, countries_path, output_path = sys.argv[1:5]
country_names = {}
with open(countries_path, encoding="utf-8") as file:
    for line in file:
        if not line.startswith("#"):
            fields = line.split("\t")
            country_names[fields[0]] = fields[4]
region_names = {}
with open(regions_path, encoding="utf-8") as file:
    for line in file:
        code, name = line.rstrip("\n").split("\t")[:2]
        region_names[code] = name

places = []
with open(cities_path, encoding="utf-8") as file:
    for line in file:
        fields = line.rstrip("\n").split("\t")
        if fields[7] in SKIPPED or len(fields[8]) != 2:
            continue
        latitude, longitude = float(fields[4]), float(fields[5])
        row = min(179, int(latitude + 90))
        column = min(359, int(longitude + 180))
        places.append((row * 360 + column, latitude, longitude, int(fields[14] or 0), fields[1], fields[8], fields[10]))
places.sort()

def city_key(country, admin):
    return country if country in CITY_COUNTRIES else f"{country}.{admin}"

main_cities = {}
for _, _, _, population, name, country, admin in places:
    key = city_key(country, admin)
    if key in CITY_REGIONS or key in CITY_COUNTRIES:
        main_cities[key] = max(main_cities.get(key, (0, "")), (population, name))
print("cities:", ", ".join(sorted(name for _, name in main_cities.values())))
missing = (CITY_REGIONS | CITY_COUNTRIES) - set(main_cities)
assert not missing, missing

names, offsets = bytearray(), {}
def name_offset(name):
    if name not in offsets:
        offsets[name] = len(names)
        names.extend(name.encode("utf-8") + b"\0")
    return offsets[name]

regions = {}
cells = array.array("I", [0] * (180 * 360 + 1))
latitudes, longitudes = array.array("i"), array.array("i")
populations, place_names, place_regions = array.array("I"), array.array("I"), array.array("H")
for cell, latitude, longitude, population, name, country, admin in places:
    name = main_cities.get(city_key(country, admin), (0, name))[1]
    cells[cell + 1] += 1
    latitudes.append(round(latitude * 100000))
    longitudes.append(round(longitude * 100000))
    populations.append(population)
    place_names.append(name_offset(name))
    place_regions.append(regions.setdefault((country, region_names.get(f"{country}.{admin}", "")), len(regions)))
for index in range(1, len(cells)):
    cells[index] += cells[index - 1]
region_offsets = array.array("I", [name_offset(name) for _, name in regions])
country_offsets = array.array("I", [name_offset(country_names[country]) for country, _ in regions])
countries = "".join(country for country, _ in regions).encode("ascii")

columns = [cells, latitudes, longitudes, populations, place_names, region_offsets, country_offsets, place_regions]
if sys.byteorder != "little":
    for column in columns:
        column.byteswap()
with open(output_path, "wb") as output:
    output.write(b"FFPLACE2")
    for value in (len(places), len(regions), len(names), 0):
        output.write(value.to_bytes(4, "little"))
    for column in columns:
        output.write(column.tobytes())
    output.write(countries)
    output.write(names)
print(f"{len(places)} places, {len(regions)} regions")
