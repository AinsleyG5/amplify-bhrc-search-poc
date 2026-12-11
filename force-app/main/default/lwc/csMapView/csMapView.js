import { LightningElement, api } from 'lwc';
import { loadScript } from 'lightning/platformResourceLoader';
import LEAFLET from '@salesforce/resourceUrl/Leaflet';
import { labels, tr } from 'c/csI18n';
import { metAndNotMet, initials, avatarClass, distanceBetween, formatDistance, rowPoint } from 'c/csUtils';

/** OpenStreetMap's standard tiles: no API key (light use, with attribution, per the OSMF tile usage policy). */
const DEFAULT_TILES = 'https://tile.openstreetmap.org/{z}/{x}/{y}.png';
const DEFAULT_ATTRIBUTION = '&copy; OpenStreetMap contributors';
const METRES_PER_MILE = 1609.344;
const CARD_W = 300;

/**
 * csMapView: the loaded results as score pins on a map (Leaflet, static resource Leaflet; tiles allowed by the
 * Candidate_Search_Map_Tiles CSP trusted site: tile.openstreetmap.org). Hover a pin for the candidate card, click it to open the candidate.
 * With a search site (a job match's location), the site is pinned with its radius, and each card says how far away.
 *
 * Pins are Leaflet divIcons that hold only the score; every candidate text is rendered by this template.
 * Events: rowopen { docId }, loadmore {}.
 */
export default class CsMapView extends LightningElement {
    @api lang;
    /** Result rows with lat / lng (CandidateSearchController.geoFields). */
    @api
    get rows() {
        return this._rows;
    }
    set rows(value) {
        this._rows = value || [];
        this.draw();
    }
    _rows = [];
    /** { lat, lng, radius, unit, place, fromJob } or null (csUtils.searchSite). */
    @api
    get site() {
        return this._site;
    }
    set site(value) {
        this._site = value || null;
        this._fitKey = null;
        this.draw();
    }
    _site = null;
    @api criteria;
    @api explanations = {};
    @api activeDocId;
    @api total = 0;
    @api hasMore = false;
    @api loadingMore = false;
    /** App Builder: tile URL and attribution (the tile host needs a CSP trusted site). */
    @api tileUrl;
    /** The Contact field(s) the coordinates come from (CandidateSearchController.geoFields), named when none are found. */
    @api coordinatesFields;
    @api tileAttribution;

    mapError = null;
    hoverDocId = null;
    hoverPoint = null;
    _map;
    _layer;
    _markers = new Map();
    _fitKey = null;
    _resize;

    get L() {
        return labels(this.lang);
    }

    async renderedCallback() {
        if (this._started) return;
        this._started = true;
        try {
            // leaflet.css is part of this component's stylesheet, so it reaches the map in any shadow mode
            await loadScript(this, `${LEAFLET}/leaflet.js`);
            this.init();
        } catch {
            this.mapError = this.L.mapUnavailable;
        }
    }

    disconnectedCallback() {
        if (this._resize) this._resize.disconnect();
        if (this._map) this._map.remove();
        this._map = null;
        this._started = false;
    }

    init() {
        const Leaflet = window.L;
        const el = this.template.querySelector('.map');
        if (!Leaflet || !el || this._map) return;
        this._map = Leaflet.map(el, { zoomControl: true, attributionControl: true, worldCopyJump: true }).setView([51.5, -0.12], 6);
        Leaflet.tileLayer(this.tileUrl || DEFAULT_TILES, {
            attribution: this.tileAttribution || DEFAULT_ATTRIBUTION,
            maxZoom: 19
        }).addTo(this._map);
        this._layer = Leaflet.layerGroup().addTo(this._map);
        this._map.on('move zoom', () => this.placeCard());
        if (typeof ResizeObserver !== 'undefined') {
            this._resize = new ResizeObserver(() => this._map && this._map.invalidateSize());
            this._resize.observe(el);
        }
        this.draw();
    }

    // ─── Pins ───────────────────────────────────────

    get points() {
        return (this._rows || []).map((r) => ({ row: r, point: rowPoint(r) })).filter((p) => p.point);
    }

    draw() {
        const Leaflet = window.L;
        if (!this._map || !Leaflet) return;
        this._layer.clearLayers();
        this._markers = new Map();
        const site = this._site;
        const bounds = [];

        if (site) {
            if (site.radius) {
                Leaflet.circle([site.lat, site.lng], {
                    radius: site.radius * (site.unit === 'km' ? 1000 : METRES_PER_MILE),
                    color: '#2f6fd0',
                    weight: 1.5,
                    dashArray: '6 6',
                    fillColor: '#4a89dc',
                    fillOpacity: 0.06,
                    interactive: false
                }).addTo(this._layer);
            }
            Leaflet.marker([site.lat, site.lng], {
                icon: Leaflet.divIcon({ className: 'cs-site', html: '<span class="cs-site-pin"></span>', iconSize: [28, 28], iconAnchor: [14, 14] }),
                keyboard: false,
                zIndexOffset: 1000
            })
                .bindTooltip(this.siteText, { direction: 'top', offset: [0, -14] })
                .addTo(this._layer);
            bounds.push([site.lat, site.lng]);
        }

        this.points.forEach(({ row, point }) => {
            const score = Math.round(Number(row.scorePct) || 0);
            const tone = score >= 80 ? 'high' : score >= 50 ? 'mid' : 'low';
            const active = row.docId === this.activeDocId || row.docId === this.hoverDocId;
            const marker = Leaflet.marker([point.lat, point.lng], {
                icon: Leaflet.divIcon({
                    className: 'cs-pin-wrap',
                    // Only a number goes into the pin's HTML
                    html: `<span class="cs-pin cs-pin-${tone}${active ? ' cs-pin-on' : ''}">${score}</span>`,
                    iconSize: [40, 26],
                    iconAnchor: [20, 30]
                }),
                riseOnHover: true,
                title: ''
            });
            marker.on('mouseover', () => this.hover(row.docId));
            marker.on('mouseout', () => this.unhover(row.docId));
            marker.on('click', () => this.dispatchEvent(new CustomEvent('rowopen', { detail: { docId: row.docId } })));
            marker.addTo(this._layer);
            this._markers.set(row.docId, marker);
            bounds.push([point.lat, point.lng]);
        });

        this.fit(bounds);
        this.placeCard();
    }

    /** Fits the pins on a new search (or a new site), not when a page is appended or a pin is hovered. */
    fit(bounds) {
        if (!bounds.length) return;
        const first = (this._rows || [])
            .slice(0, 5)
            .map((r) => r.docId)
            .join('|');
        const key = `${first}#${this._site ? `${this._site.lat},${this._site.lng},${this._site.radius}` : ''}`;
        if (key === this._fitKey) return;
        this._fitKey = key;
        if (bounds.length === 1) this._map.setView(bounds[0], 11);
        else this._map.fitBounds(bounds, { padding: [48, 48], maxZoom: 13 });
    }

    hover(docId) {
        clearTimeout(this._unhoverTimer);
        this.hoverDocId = docId;
        this.setPinState(docId, true);
        this.drawLine(docId);
        this.placeCard();
    }

    unhover(docId) {
        // eslint-disable-next-line @lwc/lwc/no-async-operation
        this._unhoverTimer = setTimeout(() => {
            if (this.hoverDocId !== docId) return;
            this.setPinState(docId, docId === this.activeDocId);
            this.hoverDocId = null;
            this.hoverPoint = null;
            this.drawLine(null);
        }, 80);
    }

    setPinState(docId, on) {
        const marker = this._markers.get(docId);
        const el = marker && marker.getElement && marker.getElement();
        const pin = el && el.querySelector('.cs-pin');
        if (pin) pin.classList.toggle('cs-pin-on', on);
    }

    /** Dashed line from the site to the hovered candidate. */
    drawLine(docId) {
        const Leaflet = window.L;
        if (this._lineLayer) {
            this._lineLayer.remove();
            this._lineLayer = null;
        }
        const site = this._site;
        const p = docId && this.points.find((x) => x.row.docId === docId);
        if (!Leaflet || !this._map || !site || !p) return;
        this._lineLayer = Leaflet.polyline(
            [
                [site.lat, site.lng],
                [p.point.lat, p.point.lng]
            ],
            { color: '#202945', weight: 2, dashArray: '4 6', interactive: false }
        ).addTo(this._map);
    }

    placeCard() {
        if (!this._map || !this.hoverDocId) return;
        const p = this.points.find((x) => x.row.docId === this.hoverDocId);
        if (!p) return;
        const pt = this._map.latLngToContainerPoint([p.point.lat, p.point.lng]);
        const size = this._map.getSize();
        this.hoverPoint = { x: pt.x, y: pt.y, w: size.x, h: size.y };
    }

    // ─── Card ───────────────────────────────────────

    get card() {
        if (!this.hoverDocId || !this.hoverPoint) return null;
        const r = (this._rows || []).find((x) => x.docId === this.hoverDocId);
        if (!r) return null;
        const chips = ((this.criteria && this.criteria.items) || []).filter((it) => it.weight !== 'excluded');
        const { met } = metAndNotMet(r);
        const metCount = chips.filter((c) => met.has(c.id)).length;
        const score = Math.round(Number(r.scorePct) || 0);
        const ex = (this.explanations || {})[r.docId];
        const site = this._site;
        const d = site ? distanceBetween(site, rowPoint(r), site.unit) : null;
        return {
            name: r.name || this.L.unnamedCandidate,
            sub: [r.title, r.city].filter(Boolean).join(' · '),
            initials: initials(r.name),
            avatarCls: avatarClass(r.contactId || r.docId),
            score,
            scoreCls: `c-score c-score-${score >= 80 ? 'high' : score >= 50 ? 'mid' : 'low'}`,
            criteria: tr('criteriaMetSummary', { met: metCount, total: chips.length }, this.lang),
            distance: d === null ? '' : tr(site.fromJob ? 'mapFromJobSite' : 'mapFromSite', { d: formatDistance(d, site.unit, this.lang) }, this.lang),
            pipeline: (r.pipeline && r.pipeline.label) || '',
            summary: ex && ex.state === 'done' ? ex.summary : ''
        };
    }

    /** Above the pin, or below it near the top edge; kept inside the map. */
    get cardStyle() {
        const p = this.hoverPoint;
        if (!p) return '';
        const left = Math.max(8, Math.min(p.x - CARD_W / 2, p.w - CARD_W - 8));
        return this.cardBelow ? `left:${left}px;top:${p.y + 10}px;width:${CARD_W}px` : `left:${left}px;bottom:${p.h - p.y + 36}px;width:${CARD_W}px`;
    }

    get cardBelow() {
        return this.hoverPoint && this.hoverPoint.y < 230;
    }

    get cardCls() {
        return `card${this.cardBelow ? ' card-below' : ''}`;
    }

    // ─── Bar ────────────────────────────────────────

    get countText() {
        const shown = this.points.length;
        return tr('mapOnMap', { shown, loaded: (this._rows || []).length, total: this.total || (this._rows || []).length }, this.lang);
    }

    get missingText() {
        const missing = (this._rows || []).length - this.points.length;
        return missing > 0 ? tr('mapNoLocation', { n: missing }, this.lang) : '';
    }

    get siteText() {
        const s = this._site;
        if (!s) return '';
        const name = s.fromJob ? this.L.mapJobSite : s.place;
        return s.radius ? tr('mapSiteRadius', { name, radius: s.radius, unit: s.unit }, this.lang) : name;
    }

    get emptyText() {
        return this.coordinatesFields ? tr('mapNoPinsFrom', { field: this.coordinatesFields }, this.lang) : this.L.mapNoPinsNoField;
    }

    get showEmpty() {
        return !this.mapError && (this._rows || []).length > 0 && this.points.length === 0;
    }

    loadMore() {
        this.dispatchEvent(new CustomEvent('loadmore'));
    }
}
