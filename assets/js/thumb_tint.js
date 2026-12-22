// Paints a hovered video card with the thumbnail's most common color.
(function () {
    'use strict';

    function mode(counts) {
        var bestKey = null;
        var best = 0;
        var key;
        for (key in counts) {
            if (counts[key] > best) {
                best = counts[key];
                bestKey = key;
            }
        }
        return bestKey === null ? null : parseInt(bestKey, 10);
    }

    function dominant(img) {
        var canvas = document.createElement('canvas');
        var width = 32;
        var height = 18;
        var ctx = canvas.getContext('2d', { willReadFrequently: true });
        var data;
        var counts = {};
        var fallback = {};
        var i;
        var r;
        var g;
        var b;
        var max;
        var min;
        var key;
        var lum;

        if (!ctx || !img.naturalWidth) return null;
        canvas.width = width;
        canvas.height = height;

        try {
            ctx.drawImage(img, 0, 0, width, height);
            data = ctx.getImageData(0, 0, width, height).data;
        } catch (e) {
            return null;
        }

        for (i = 0; i < data.length; i += 4) {
            if (data[i + 3] < 200) continue;
            r = data[i];
            g = data[i + 1];
            b = data[i + 2];
            key = String(((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4));
            fallback[key] = (fallback[key] || 0) + 1;
            max = r > g ? (r > b ? r : b) : (g > b ? g : b);
            min = r < g ? (r < b ? r : b) : (g < b ? g : b);
            lum = (r + g + b) / 3;
            if (lum < 28 || lum > 235) continue;
            if (max - min < 18 && lum > 180) continue;
            counts[key] = (counts[key] || 0) + 1;
        }

        key = mode(counts);
        if (key === null) key = mode(fallback);
        if (key === null) return null;

        r = ((key >> 8) & 15) * 17;
        g = ((key >> 4) & 15) * 17;
        b = (key & 15) * 17;
        return 'rgba(' + r + ',' + g + ',' + b + ',0.3)';
    }

    function tint(card) {
        var img;
        var box;

        if (!card || card.getAttribute('data-tinted') === '1') return;
        img = card.querySelector('img.thumbnail');
        if (!img) return;

        function apply() {
            var color = dominant(img);
            card.setAttribute('data-tinted', '1');
            if (!color) return;
            box = card.querySelector('.h-box') || card;
            box.style.setProperty('--thumb-tint', color);
        }

        if (img.complete && img.naturalWidth) apply();
        else img.addEventListener('load', apply, { once: true });
    }

    function cardFrom(node) {
        if (!node || !node.closest) return null;
        var card = node.closest('.pure-u-1.pure-u-md-1-4');
        if (card && !card.closest('.navbar')) return card;
        card = node.closest('.watch-rail .pure-u-1');
        return card || null;
    }

    document.addEventListener('mouseover', function (event) {
        tint(cardFrom(event.target));
    });

    document.querySelectorAll('.pure-u-1.pure-u-md-1-4, .watch-rail .pure-u-1').forEach(function (card) {
        if (!card.closest('.navbar')) tint(card);
    });
})();
