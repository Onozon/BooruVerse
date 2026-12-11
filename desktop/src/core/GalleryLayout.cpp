#include "core/GalleryLayout.h"

#include <algorithm>
#include <cmath>

namespace {
constexpr double kSpacing = 10;
constexpr double kCaption = 22;
constexpr double kMinTile = 72;

int columnCount(double innerWidth, int preferredTileWidth, int maxColumns) {
    if (innerWidth <= 0)
        return 1;
    const double tile = std::max(double(preferredTileWidth), 1.0);
    const int raw = int((innerWidth + kSpacing) / (tile + kSpacing));
    return std::clamp(raw, 1, std::max(1, maxColumns));
}

double columnWidth(double innerWidth, int columns) {
    if (innerWidth <= 0 || columns <= 0)
        return kMinTile;
    const double spacing = kSpacing * std::max(columns - 1, 0);
    return std::floor(std::max(0.0, innerWidth - spacing) / columns);
}

double tileHeight(const BooruPost &post, double width) {
    const double aspect = std::max(post.aspectRatio(), 0.2);
    return width / aspect + kCaption;
}
}

GalleryLayoutResult buildGalleryLayout(const QVector<BooruPost> &posts, double innerWidth, int preferredTileWidth,
                                       TilingMode mode, bool compact) {
    GalleryLayoutResult result;
    const int maxCols = compact ? 3 : 10;
    result.columns = columnCount(innerWidth, preferredTileWidth, maxCols);
    result.columnWidth = columnWidth(innerWidth, result.columns);
    result.indexesByColumn.resize(result.columns);
    result.columnHeights.fill(0.0, result.columns);
    result.mode = mode;
    extendGalleryLayout(result, posts);
    return result;
}

void extendGalleryLayout(GalleryLayoutResult &layout, const QVector<BooruPost> &posts) {
    const int previousCount = int(layout.frames.size());
    if (posts.size() <= previousCount)
        return;
    layout.frames.resize(posts.size());

    if (layout.mode == TilingMode::Columns) {
        auto &heights = layout.columnHeights;
        for (int i = previousCount; i < posts.size(); ++i) {
            const double h = tileHeight(posts[i], layout.columnWidth);
            const int column = int(std::min_element(heights.cbegin(), heights.cend()) - heights.cbegin());
            layout.frames[i] = QRectF(column * (layout.columnWidth + kSpacing), heights[column], layout.columnWidth, h);
            heights[column] += h + kSpacing;
            layout.indexesByColumn[column].append(i);
        }
        layout.contentHeight = *std::max_element(heights.cbegin(), heights.cend());
        return;
    }

    // New posts can fill and resize the last partial adaptive row.
    const int partialCount = previousCount % layout.columns;
    int i = previousCount - partialCount;
    double y = layout.contentHeight;
    if (partialCount > 0) {
        y = layout.frames[i].top();
        for (int c = 0; c < partialCount; ++c)
            layout.indexesByColumn[c].removeLast();
    }
    while (i < posts.size()) {
        const int rowCount = std::min(layout.columns, int(posts.size() - i));
        double rowH = 0;
        for (int c = 0; c < rowCount; ++c) {
            const double h = tileHeight(posts[i + c], layout.columnWidth);
            layout.frames[i + c] = QRectF(c * (layout.columnWidth + kSpacing), y, layout.columnWidth, h);
            layout.indexesByColumn[c].append(i + c);
            rowH = std::max(rowH, h);
        }
        y += rowH + kSpacing;
        i += rowCount;
    }
    layout.contentHeight = y;
}

QVector<int> GalleryLayoutResult::indexesInYRange(double top, double bottom) const {
    if (bottom < top)
        std::swap(top, bottom);

    QVector<int> result;
    for (const auto &column : indexesByColumn) {
        auto item = std::lower_bound(column.cbegin(), column.cend(), top, [this](int index, double position) {
            return frames[index].bottom() < position;
        });
        for (; item != column.cend() && frames[*item].top() <= bottom; ++item)
            result.append(*item);
    }
    std::sort(result.begin(), result.end());
    return result;
}
