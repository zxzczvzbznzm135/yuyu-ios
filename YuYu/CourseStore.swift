import Foundation

@MainActor
final class CourseStore: ObservableObject {
    @Published private(set) var courses: [Course] = []

    private var fileURL: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("courses.json")
    }

    init() {
        load()
    }

    func add(_ course: Course) {
        courses.append(course)
        save()
    }

    func update(_ course: Course) {
        guard let index = courses.firstIndex(where: { $0.id == course.id }) else { return }
        courses[index] = course
        save()
    }

    func delete(_ course: Course) {
        courses.removeAll { $0.id == course.id }
        save()
    }

    func courses(inWeek week: Int) -> [Course] {
        courses.filter { $0.occurs(inWeek: week) }
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([Course].self, from: data) else {
            courses = []
            return
        }
        courses = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(courses) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
