#include "core/GalleryLayout.h"

#include <iostream>

int main() {
    QVector<BooruPost> posts;
    for (int i = 0; i < 87; ++i) {
        BooruPost post;
        post.width = 200 + i % 7 * 70;
        post.height = 180 + i % 9 * 180;
        posts.append(post);
    }

    for (const auto mode : {TilingMode::Adaptive, TilingMode::Columns}) {
        auto extended = buildGalleryLayout(posts.mid(0, 11), 820, 160, mode, false);
        extendGalleryLayout(extended, posts.mid(0, 28));
        extendGalleryLayout(extended, posts);
        const auto full = buildGalleryLayout(posts, 820, 160, mode, false);
        if (extended.frames != full.frames || extended.contentHeight != full.contentHeight) {
            std::cerr << "Incremental frames do not match a full layout\n";
            return 1;
        }

        for (double top = -40; top < full.contentHeight + 50; top += 113) {
            const double bottom = top + 534;
            QVector<int> expected;
            for (int index = 0; index < full.frames.size(); ++index) {
                const auto &frame = full.frames[index];
                if (frame.bottom() >= top && frame.top() <= bottom)
                    expected.append(index);
            }
            if (extended.indexesInYRange(top, bottom) != expected || extended.indexesInYRange(bottom, top) != expected) {
                std::cerr << "Indexed viewport does not match frame intersections\n";
                return 1;
            }
        }
    }
}
